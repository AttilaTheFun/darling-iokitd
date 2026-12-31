/*
 * This file is part of Darling.
 *
 * Copyright (C) 2026 Darling Developers
 *
 * Darling is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */
// The driver of the DiskImages framework, for images attached read-only (hdiutil attach). A process of the framework's has the
// image open and decodes it: it describes the image to the controller (IOHDIXController), which makes a drive of it, connects to
// the drive, lends it a buffer, and then asks again and again for the next request: so many blocks from there on, into the buffer.
//
// All blocks are read at once here, into a file. When it is whole, the disk and its partitions are published as a Mac has them, and
// the disk arbitration daemon goes on from there. The disk is gone when the framework's process closes its connection.
//
// What the calls look like was learned from the calls themselves.
#include "IOUserClient.h"
#include "DiskPartitions.h"
#include "ServiceRegistry.h"
#include "iokitDispatch.h"
#include "iokitd.h"
#include <IOKit/IOKitKeys.h>
#include <IOKit/IOCFUnserialize.h>
#include <mach/mig_errors.h>
#include <sys/stat.h>
#include <dirent.h>
#include <fcntl.h>
#include <libproc.h>
#include <unistd.h>
#include <cstdio>
#include <algorithm>
#include <cstdlib>
#include <deque>
#include <string>
#include <vector>
#import <Foundation/NSString.h>
#import <Foundation/NSArray.h>
#import <Foundation/NSData.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSNumber.h>


// Where the disks' blocks are, and what makes these files and those in /dev the devices of a disk: libsystem_kernel's
// helper/disk/disk_device.h, which shows them as such
static const char* const DisksFolder = "/Volumes/SystemRoot/var/tmp/juicebox-disks";
static const long DiskStamp = 913000000;
static const mode_t DiskEjected = 01000; // (set on a disk's blocks by who ejects it)

static bool stampDevice(int file, uid_t owner, int minor, bool raw, uint32_t blockSize)
{
	const struct timespec stamp = { DiskStamp, DiskStamp + (minor << 4 | raw << 3 | (__builtin_ctz(blockSize) - 9)) };
	const struct timespec times[2] = { stamp, stamp };
	return fchown(file, owner, 20 /* staff */) == 0 && fchmod(file, 0440) == 0 && futimens(file, times) == 0;
}

// /dev/disk4 and /dev/rdisk4
static bool makeDevices(const std::string& name, uid_t owner, int minor, uint32_t blockSize)
{
	bool made = true;
	for (int raw = 0; raw < 2; raw++)
	{
		const std::string path = "/dev/" + std::string(raw ? "r" : "") + name;
		unlink(path.c_str());
		int file = open(path.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0400);
		made = file >= 0 && stampDevice(file, owner, minor, raw, blockSize) && made;
		if (file >= 0)
			close(file);
	}
	return made;
}

static uid_t userOf(pid_t process)
{
	struct proc_bsdinfo info = {};
	return proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) == sizeof(info) ? info.pbi_uid : 0;
}

static bool traced()
{
	static bool traced = getenv("IOKITD_TRACE");
	return traced;
}

// One of the services that a disk is made of
class DiskService : public IOService
{
public:
	DiskService(const char* name, const char* superclass, NSDictionary* properties) : m_name(name), m_superclass(superclass), m_properties([properties mutableCopy]) {}
	~DiskService() override { [m_properties release]; }

	const char* className() const override { return m_name; }
	NSDictionary* getProperties() override { return m_properties; }
	bool conformsTo(const char* name) override { return strcmp(name, m_name) == 0 || (m_superclass && strcmp(name, m_superclass) == 0) || IOService::conformsTo(name); }

	NSDictionary* matchingDictionary() override
	{
		NSString* name = [NSString stringWithUTF8String: m_name];
		NSMutableDictionary* matching = [NSMutableDictionary dictionaryWithDictionary: @{ @"IOProviderClass": name, @"IOClass": name }];
		// (properties that a matching dictionary may name directly, as IOBSDNameMatching does)
		for (NSString* key in @[ @"BSD Name", @"BSD Major", @"BSD Minor", @"BSD Unit", @"Whole", @"Leaf", @"Content", @"Content Hint", @"Removable", @"Ejectable", @"Writable", @"Size", @"Preferred Block Size" ])
			if (m_properties[key])
				matching[key] = m_properties[key];
		return matching;
	}

protected:
	const char* m_name;
	const char* m_superclass;
	NSMutableDictionary* m_properties;
};

class DiskImageDrive : public DiskService
{
public:
	DiskImageDrive(ServiceRegistry* registry, NSDictionary* image, uint32_t unit)
		: DiskService("IOHDIXHDDriveOutKernel", "IOHDIXHDDrive", image), m_registry(registry)
	{
		m_blocks = [m_properties[@"blockcount"] unsignedLongLongValue];
		m_blockSize = [m_properties[@"blocksize"] unsignedIntValue];
		[m_properties addEntriesFromDictionary: @{
			@"IOClass": @"IOHDIXHDDriveOutKernel", @"IOUserClientClass": @"IOHDIXHDDriveOutKernelUserClient", @"IOUnit": @(unit),
			@"Product Name": @"Disk Image", @"Physical Interconnect": @"Virtual Interface", @"removable": @YES, @"ejectable": @YES, @"lockable": @YES,
			@"owner-uid": @(m_owner),
			@"IOMaximumByteCountRead": @2097152, @"IOMaximumByteCountWrite": @2097152, @"IOStorageFeatures": @{ @"Unmap": @YES },
		}];
	}

	IOReturn newUserClient(uint32_t type, IOUserClient** client) override;

private:
	// What the framework's process is asked, and what it answers
	struct Request { uint32_t signature, command; uint64_t block, count, tag, buffer, bufferSize; };
	struct Answer { uint32_t signature, command; uint64_t block, count, tag, buffer, bytes; uint32_t error; } __attribute__((packed));
	enum : uint32_t { RequestSignature = 'DIqs', AnswerSignature = 'DIpy', ReadCommand = 1 };

	class Client : public IOUserClient
	{
	public:
		Client(DiskImageDrive* drive) : m_drive(drive) { m_drive->m_client = this; }
		~Client() override
		{
			if (m_drive->m_client == this)
				m_drive->m_client = nullptr;
			if (MACH_PORT_VALID(m_waiting))
				mach_port_deallocate(mach_task_self(), m_waiting);
			m_drive->finished();
		}

		const char* className() const override { return "IOHDIXHDDriveOutKernelUserClient"; }
		NSDictionary* matchingDictionary() override { return @{}; }
		NSDictionary* getProperties() override { return @{}; }
		IOExternalMethod* getExternalMethodForIndex(UInt32 index) override { return nullptr; }

		IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments* a) override
		{
			const Request* in = a->structureInputSize == sizeof(Request) ? (const Request*) a->structureInput : nullptr;
			switch (selector)
			{
			case 0: // the drive is to start
				return m_drive->start();
			case 1: // the next request, when there is one
				if (!in || in->signature != RequestSignature || a->structureOutputSize < sizeof(Request) || MACH_PORT_VALID(m_waiting))
					return kIOReturnBadArgument;
				m_buffer = in->buffer;
				m_bufferSize = in->bufferSize;
				if (m_ended)
					return kIOReturnNotAttached;
				m_waiting = g_iokitReplyPort;
				ask();
				return MIG_NO_REPLY;
			case 2: // how the last one went
				if (a->structureInputSize != sizeof(Answer) || ((const Answer*) a->structureInput)->signature != AnswerSignature)
					return kIOReturnBadArgument;
				m_drive->answered(*(const Answer*) a->structureInput);
				return kIOReturnSuccess;
			case 3: // (the buffer; each request names it too)
				return kIOReturnSuccess;
			default:
				fprintf(stderr, "iokitd: disk images: method %u of a drive isn't known\n", selector);
				return kIOReturnUnsupported;
			}
		}

		// The disk is ejected: there will be no other request, and the framework's process closes its connection
		void end()
		{
			m_ended = true;
			if (MACH_PORT_VALID(m_waiting))
				iokitSendMethodReply(m_waiting, kIOReturnNotAttached, nullptr, 0);
			m_waiting = MACH_PORT_NULL;
		}

		void ask()
		{
			Request request = { RequestSignature, ReadCommand, 0, 0, 0, m_buffer, m_bufferSize };
			if (!MACH_PORT_VALID(m_waiting) || !m_drive->nextRequest(&request))
				return;
			iokitSendMethodReply(m_waiting, kIOReturnSuccess, &request, sizeof(request));
			m_waiting = MACH_PORT_NULL;
		}

	private:
		DiskImageDrive* m_drive;
		mach_port_t m_waiting = MACH_PORT_NULL; // where the next request is waited for
		uint64_t m_buffer = 0, m_bufferSize = 0;
		bool m_ended = false;
	};

	IOReturn start()
	{
		mkdir(DisksFolder, 0755);
		for (m_disk = 4; m_file < 0 && m_disk < 256; m_disk++)
		{
			m_path = std::string(DisksFolder) + "/disk" + std::to_string(m_disk);
			m_file = open(m_path.c_str(), O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0444);
		}
		m_disk--;
		if (m_file < 0 || ftruncate(m_file, m_blocks * m_blockSize) != 0)
			return kIOReturnNoSpace;
		m_changes = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, m_file, DISPATCH_VNODE_ATTRIB, dispatch_get_main_queue());
		dispatch_source_set_event_handler(m_changes, ^{
			struct stat now;
			if (m_file >= 0 && m_client && fstat(m_file, &now) == 0 && (now.st_mode & DiskEjected))
				m_client->end();
		});
		dispatch_resume(m_changes);
		return kIOReturnSuccess;
	}

	bool nextRequest(Request* request)
	{
		if (m_file < 0 || m_read >= m_blocks)
			return false;
		uint64_t most = request->bufferSize / m_blockSize;
		request->block = m_read;
		request->count = m_blocks - m_read < most ? m_blocks - m_read : most;
		return true;
	}

	void answered(const Answer& answer)
	{
		if (answer.command != ReadCommand || answer.block != m_read || m_read >= m_blocks)
			return;
		if (answer.error || answer.bytes != answer.count * m_blockSize || !take(answer.buffer, answer.bytes, m_read * m_blockSize))
		{
			// (nothing is published then, and the framework says that there is no file system)
			fprintf(stderr, "iokitd: disk images: block %llu and the following: error %u, %llu bytes\n", (uint64_t) answer.block, answer.error, (uint64_t) answer.bytes);
			m_read = m_blocks;
			return;
		}
		m_read += answer.count;
		if (m_read >= m_blocks)
			publish();
	}

	// From the buffer in the framework's process into the disk's file
	bool take(uint64_t from, uint32_t length, uint64_t to)
	{
		char path[64];
		snprintf(path, sizeof(path), "/proc/%d/mem", (int) g_iokitCurrentCallerPID);
		int memory = open(path, O_RDONLY | O_CLOEXEC);
		m_bytes.resize(length);
		bool whole = memory >= 0 && pread(memory, m_bytes.data(), length, (off_t) from) == (ssize_t) length;
		if (memory >= 0)
			close(memory);
		return whole && pwrite(m_file, m_bytes.data(), length, (off_t) to) == (ssize_t) length;
	}

	DiskService* add(const char* name, const char* superclass, const std::string& inPlane, IORegistryEntry* parent, NSDictionary* properties)
	{
		DiskService* service = new DiskService(name, superclass, properties);
		service->registerInPlane(kIOServicePlane, inPlane.c_str(), parent);
		m_parts.push_back(service);
		return service;
	}

	// (names from a stranger's file: any bytes)
	static NSString* textOf(const std::string& text)
	{
		return [NSString stringWithUTF8String: text.c_str()] ?: [NSString stringWithCString: text.c_str() encoding: NSMacOSRomanStringEncoding] ?: @"";
	}

	// The blocks of a partition, in a file of their own as a disk's are: what opens /dev/disk4s1 has a device from 0 to its size
	int makeBlocks(const std::string& name, const DiskPartitions::Partition& partition)
	{
		const std::string path = std::string(DisksFolder) + "/" + name;
		int file = open(path.c_str(), O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0444);
		if (file < 0)
			return -1;
		m_partitionBlocks.push_back(path);
		m_bytes.resize(1 << 20);
		for (uint64_t at = 0; at < partition.size; )
		{
			const size_t length = std::min<uint64_t>(m_bytes.size(), partition.size - at);
			if (pread(m_file, m_bytes.data(), length, (off_t) (partition.base + at)) != (ssize_t) length || pwrite(file, m_bytes.data(), length, (off_t) at) != (ssize_t) length)
			{
				close(file);
				return -1;
			}
			at += length;
		}
		return file;
	}

	DiskService* addMedium(const std::string& inPlane, IORegistryEntry* parent, NSString* content, const DiskPartitions::Partition* partition)
	{
		static int minors = 20; // (below them those of the machine's own disks)
		const int minor = minors++;
		const std::string name = "disk" + std::to_string(m_disk) + (partition ? "s" + std::to_string(partition->number) : "");
		NSMutableDictionary* properties = [NSMutableDictionary dictionaryWithDictionary: @{
			@"Content": content, @"Content Hint": partition ? content : @"", @"Removable": @YES, @"Ejectable": @YES, @"Writable": @NO, @"Open": @NO,
			@"Whole": partition ? @NO : @YES, @"Leaf": partition || content.length == 0 ? @YES : @NO, @"Preferred Block Size": @(m_blockSize),
			@"Size": @(partition ? partition->size : m_blocks * m_blockSize), @"BSD Name": textOf(name),
			@"BSD Unit": @(m_disk), @"BSD Major": @1, @"BSD Minor": @(minor), @"IOClass": @"IOMedia",
		}];
		if (partition)
		{
			properties[@"Base"] = @(partition->base);
			properties[@"Partition ID"] = @(partition->number);
			if (!partition->uuid.empty())
			{
				properties[@"UUID"] = textOf(partition->uuid);
				properties[@"GPT Attributes"] = @(partition->attributes);
			}
		}
		else
			properties[@"IOMediaIcon"] = @{ @"CFBundleIdentifier": @"com.apple.iokit.IOStorageFamily", @"IOBundleResourceFile": @"Removable.icns" };
		int blocks = partition ? makeBlocks(name, *partition) : m_file;
		if (blocks < 0 || !makeDevices(name, m_owner, minor, m_blockSize) || !stampDevice(blocks, m_owner, minor, false, m_blockSize))
			fprintf(stderr, "iokitd: disk images: /dev/%s isn't made: %s\n", name.c_str(), strerror(errno));
		if (partition && blocks >= 0)
			close(blocks);
		m_devices.push_back(name);
		DiskService* medium = add("IOMedia", nullptr, inPlane, parent, properties);
		add("IOMediaBSDClient", nullptr, "IOMediaBSDClient", medium, @{ @"IOClass": @"IOMediaBSDClient", @"IOProviderClass": @"IOMedia", @"IOMatchCategory": @"IOMediaBSDClient", @"IOResourceMatch": @"IOBSD" });
		return medium;
	}

	void publish()
	{
		NSMutableDictionary* protocol = [NSMutableDictionary dictionaryWithDictionary: @{ @"Physical Interconnect": @"Virtual Interface", @"Physical Interconnect Location": @"File" }];
		if (m_properties[@"image-path"])
			protocol[@"Virtual Interface Location Path"] = m_properties[@"image-path"];
		DiskService* device = add("IODiskImageBlockStorageDeviceOutKernel", "IOBlockStorageDevice", "IODiskImageBlockStorageDeviceOutKernel", this, @{
			@"autodiskmount": m_properties[@"autodiskmount"] && ![m_properties[@"autodiskmount"] boolValue] ? @NO : @YES, @"device-type": @"Generic", @"IOMinimumSegmentAlignmentByteCount": @4, @"Protocol Characteristics": protocol,
			@"Device Characteristics": @{ @"Product Name": @"Disk Image", @"Vendor Name": @"Apple", @"Product Revision Level": @"704" } });
		DiskService* driver = add("IOBlockStorageDriver", nullptr, "IOBlockStorageDriver", device, @{ @"IOClass": @"IOBlockStorageDriver", @"IOProviderClass": @"IOBlockStorageDevice", @"IOPropertyMatch": @{ @"device-type": @"Generic" }, @"IOMatchCategory": @"IODefaultMatchCategory" });
		const DiskPartitions map = DiskPartitions::read(m_file, m_blocks * m_blockSize, m_blockSize);
		DiskService* whole = addMedium(std::string("Apple ") + ([m_properties[@"image-type"] UTF8String] ?: "disk image") + " Media", driver,
			map.scheme == DiskPartitions::Guid ? @"GUID_partition_scheme" : map.scheme == DiskPartitions::Apple ? @"Apple_partition_scheme" : @"", nullptr);
		if (map.scheme != DiskPartitions::None)
		{
			const char* const name = map.scheme == DiskPartitions::Guid ? "IOGUIDPartitionScheme" : "IOApplePartitionScheme";
			NSMutableDictionary* properties = [NSMutableDictionary dictionaryWithDictionary: @{ @"IOClass": @(name), @"IOProviderClass": @"IOMedia", @"IOMatchCategory": @"IOStorage", @"IOPropertyMatch": @{ @"Whole": @YES } }];
			if (!map.uuid.empty())
				properties[@"UUID"] = textOf(map.uuid);
			DiskService* scheme = add(name, "IOPartitionScheme", name, whole, properties);
			for (const DiskPartitions::Partition& partition : map.partitions)
				addMedium((partition.name.empty() ? "Untitled " + std::to_string(partition.number) : partition.name) + "@" + std::to_string(partition.number), scheme, textOf(partition.content), &partition);
		}
		// (whole first, then what is told of it: who hears of the disk finds it complete)
		for (DiskService* part : m_parts)
			m_registry->registerService(part);
	}

	void finished()
	{
		for (auto part = m_parts.rbegin(); part != m_parts.rend(); ++part)
			m_registry->unregisterService(*part);
		for (auto part = m_parts.rbegin(); part != m_parts.rend(); ++part)
		{
			(*part)->detachFromPlane(kIOServicePlane);
			(*part)->release();
		}
		m_parts.clear();
		for (const std::string& name : m_devices)
		{
			unlink(("/dev/" + name).c_str());
			unlink(("/dev/r" + name).c_str());
		}
		m_devices.clear();
		for (const std::string& path : m_partitionBlocks)
			unlink(path.c_str());
		m_partitionBlocks.clear();
		if (m_changes)
		{
			dispatch_source_cancel(m_changes);
			dispatch_release(m_changes);
			m_changes = nullptr;
		}
		if (m_file >= 0)
		{
			close(m_file);
			unlink(m_path.c_str());
		}
		m_file = -1;
		m_registry->unregisterService(this);
		detachFromPlane(kIOServicePlane);
		releaseLater();
	}

	ServiceRegistry* m_registry;
	uint64_t m_blocks, m_read = 0;
	uint32_t m_blockSize;
	int m_disk = 0, m_file = -1;
	Client* m_client = nullptr;
	dispatch_source_t m_changes = nullptr;
	uid_t m_owner = userOf(g_iokitCurrentCallerPID); // who attaches it
	std::vector<std::string> m_devices, m_partitionBlocks;
	std::string m_path;
	std::vector<uint8_t> m_bytes;
	std::vector<DiskService*> m_parts;
};

IOReturn DiskImageDrive::newUserClient(uint32_t type, IOUserClient** client)
{
	*client = new Client(this);
	return kIOReturnSuccess;
}

class DiskImageController : public DiskService
{
public:
	DiskImageController(ServiceRegistry* registry) : DiskService("IOHDIXController", nullptr, @{
		@"IOClass": @"IOHDIXController", @"IOMatchCategory": @"IOHDIXController", @"IOProviderClass": @"IOResources", @"IOResourceMatch": @"IOKit",
	}), m_registry(registry) {}

	IOReturn newUserClient(uint32_t type, IOUserClient** client) override
	{
		*client = new Client(this);
		return kIOReturnSuccess;
	}

private:
	// A connection to the controller has one call: make a drive of what is described
	class Client : public IOUserClient
	{
	public:
		Client(DiskImageController* controller) : m_controller(controller) {}

		const char* className() const override { return "IOHDIXControllerUserClient"; }
		NSDictionary* matchingDictionary() override { return @{}; }
		NSDictionary* getProperties() override { return @{}; }
		IOExternalMethod* getExternalMethodForIndex(UInt32 index) override { return nullptr; }

		IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments* a) override
		{
			struct Description { uint32_t signature, kind; uint64_t text, length; };
			const Description* of = (const Description*) a->structureInput;
			if (selector != 0 || !of || a->structureInputSize < sizeof(Description) || of->signature != 0xbeeffeed || of->length > 1 << 20 || a->structureOutputSize < 4)
				return kIOReturnBadArgument;
			char path[64];
			snprintf(path, sizeof(path), "/proc/%d/mem", (int) g_iokitCurrentCallerPID);
			int memory = open(path, O_RDONLY | O_CLOEXEC);
			std::vector<char> text(of->length + 1);
			bool whole = memory >= 0 && pread(memory, text.data(), of->length, (off_t) of->text) == (ssize_t) of->length;
			if (memory >= 0)
				close(memory);
			CFTypeRef image = whole ? IOCFUnserialize(text.data(), nullptr, 0, nullptr) : nullptr;
			IOReturn result = image && CFGetTypeID(image) == CFDictionaryGetTypeID() ? m_controller->add((NSDictionary*) image, (uint32_t*) a->structureOutput) : kIOReturnBadArgument;
			if (image)
				CFRelease(image);
			return result;
		}

	private:
		DiskImageController* m_controller;
	};

	IOReturn add(NSDictionary* image, uint32_t* unit)
	{
		if (traced())
			fprintf(stderr, "iokitd: disk images: %s\n", (const char*) [(NSString*) [image description] UTF8String]);
		// (some of the system's own a Mac's kernel reads by itself, and the system does without them; and nothing is written here)
		uint32_t blockSize = [image[@"blocksize"] unsignedIntValue];
		if (image[@"hdik-unique-identifier"] || ![image[@"write-protected"] boolValue] || blockSize < 512 || blockSize > 4096 || (blockSize & (blockSize - 1)))
			return kIOReturnUnsupported;
		DiskImageDrive* drive = new DiskImageDrive(m_registry, image, m_units);
		drive->registerInPlane(kIOServicePlane, "IOHDIXHDDriveOutKernel", this);
		m_registry->registerService(drive);
		*unit = m_units++;
		return kIOReturnSuccess;
	}

	ServiceRegistry* m_registry;
	uint32_t m_units = 0; // (the next drive's IOUnit, by which the framework finds the one it asked for)
};

// What a machine that was switched off with a disk attached has left
static void removeLeftovers()
{
	for (const char* folder : { DisksFolder, "/dev" })
	{
		DIR* entries = opendir(folder);
		if (!entries)
			continue;
		while (struct dirent* entry = readdir(entries))
			if (strncmp(entry->d_name, "disk", 4) == 0 || strncmp(entry->d_name, "rdisk", 5) == 0)
				unlinkat(dirfd(entries), entry->d_name, 0);
		closedir(entries);
	}
}

void registerDiskImages(ServiceRegistry* registry, IORegistryEntry* resources)
{
	removeLeftovers();
	DiskImageController* controller = new DiskImageController(registry);
	registry->registerService(controller);
	controller->registerInPlane(kIOServicePlane, "IOHDIXController", resources);
}
