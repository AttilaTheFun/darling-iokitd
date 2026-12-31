#include "ProgramRights.h"
#include "iokitDispatch.h"
#include <fcntl.h>
#include <sys/types.h>
#include <unistd.h>
#include <cstdint>
#include <cstring>
#include <vector>
#import <Foundation/Foundation.h>

extern pid_t g_iokitCurrentCallerPID;
extern "C" int __darling_program_open(int pid); // libsystem_kernel

static uint32_t big(const uint8_t* p) { return (uint32_t) p[0] << 24 | (uint32_t) p[1] << 16 | (uint32_t) p[2] << 8 | p[3]; }
static uint32_t little(const uint8_t* p) { return (uint32_t) p[3] << 24 | (uint32_t) p[2] << 16 | (uint32_t) p[1] << 8 | p[0]; }
static bool readAt(int fd, uint64_t at, void* to, size_t size) { return pread(fd, to, size, (off_t) at) == (ssize_t) size; }

// The part of a file of several that runs: applehost's slice_offset.
static uint64_t partThatRuns(int fd)
{
	uint8_t head[8], arch[20];
	uint64_t base = 0;
	if (!readAt(fd, 0, head, sizeof(head)) || big(head) != 0xcafebabe)
		return 0;
	for (uint32_t i = 0; i < big(head + 4) && i < 204 && readAt(fd, 8 + 20 * i, arch, sizeof(arch)); i++)
	{
		const bool arm64e = (big(arch + 4) & 0xffffff) == 2;
		if (big(arch) != 0x0100000c || (!arm64e && base))
			continue;
		base = big(arch + 8);
		if (arm64e)
			break;
	}
	return base;
}

// The property list in the file's signature. The file may be anybody's: every length is checked, and none is taken beyond 1 MB.
static std::vector<uint8_t> entitlementsOf(int fd)
{
	static const uint32_t Most = 1 << 20;
	std::vector<uint8_t> none;
	const uint64_t base = partThatRuns(fd);
	uint8_t header[32];
	if (!readAt(fd, base, header, sizeof(header)) || little(header) != 0xfeedfacf || little(header + 20) > Most)
		return none;
	std::vector<uint8_t> commands(little(header + 20));
	if (!readAt(fd, base + sizeof(header), commands.data(), commands.size()))
		return none;
	uint64_t signature = 0;
	for (size_t at = 0, i = 0; i < little(header + 16) && at + 16 <= commands.size(); i++)
	{
		const uint32_t size = little(&commands[at + 4]);
		if (little(&commands[at]) == 0x1d /* LC_CODE_SIGNATURE */)
			signature = base + little(&commands[at + 8]);
		if (size < 8)
			return none;
		at += size;
	}
	uint8_t super[12], index[8], blob[8];
	if (!signature || !readAt(fd, signature, super, sizeof(super)) || big(super) != 0xfade0cc0)
		return none;
	for (uint32_t i = 0; i < big(super + 8) && i < 64 && readAt(fd, signature + 12 + 8 * i, index, sizeof(index)); i++)
	{
		const uint64_t at = signature + big(index + 4);
		if (big(index) != 5 || !readAt(fd, at, blob, sizeof(blob)) || big(blob) != 0xfade7171 || big(blob + 4) <= 8 || big(blob + 4) > Most)
			continue;
		std::vector<uint8_t> list(big(blob + 4) - 8);
		return readAt(fd, at + 8, list.data(), list.size()) ? list : none;
	}
	return none;
}

bool callerIsEntitled(const char* name)
{
	const int fd = __darling_program_open(g_iokitCurrentCallerPID);
	if (fd < 0)
		return false;
	const std::vector<uint8_t> list = entitlementsOf(fd);
	close(fd);
	if (list.empty())
		return false;
	bool entitled = false;
	@autoreleasepool
	{
		id all = [NSPropertyListSerialization propertyListWithData: [NSData dataWithBytes: list.data() length: list.size()] options: 0 format: NULL error: NULL];
		if ([all isKindOfClass: [NSDictionary class]])
			entitled = CFEqual((CFTypeRef) ([all objectForKey: [NSString stringWithUTF8String: name]] ?: (id) kCFBooleanFalse), kCFBooleanTrue);
	}
	return entitled;
}
