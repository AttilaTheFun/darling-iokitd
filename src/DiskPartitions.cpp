/*
 This file is part of Darling.

 Darling is free software: you can redistribute it and/or modify
 it under the terms of the GNU General Public License as published by
 the Free Software Foundation, either version 3 of the License, or
 (at your option) any later version.

 Darling is distributed in the hope that it will be useful,
 but WITHOUT ANY WARRANTY; without even the implied warranty of
 MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 GNU General Public License for more details.

 You should have received a copy of the GNU General Public License
 along with Darling.  If not, see <http://www.gnu.org/licenses/>.
*/


#include "DiskPartitions.h"
#include <cstdio>
#include <cstring>
#include <unistd.h>

// (the numbers of a GUID partition map are little endian, those of an Apple partition map big endian)
template <typename Number>
static Number little(const uint8_t* bytes)
{
	Number number = 0;
	for (size_t i = sizeof(Number); i-- > 0; )
		number = (Number) (number << 8 | bytes[i]);
	return number;
}

static uint32_t big(const uint8_t* bytes)
{
	return (uint32_t) bytes[0] << 24 | bytes[1] << 16 | bytes[2] << 8 | bytes[3];
}

static bool readAt(int file, uint64_t at, uint64_t length, uint64_t size, std::vector<uint8_t>& bytes)
{
	if (at > size || length > size - at)
		return false;
	bytes.resize(length);
	return pread(file, bytes.data(), length, (off_t) at) == (ssize_t) length;
}

static uint32_t crc32(const uint8_t* bytes, size_t length)
{
	uint32_t crc = ~0u;
	for (size_t i = 0; i < length; i++)
	{
		crc ^= bytes[i];
		for (int bit = 0; bit < 8; bit++)
			crc = crc >> 1 ^ (crc & 1 ? 0xedb88320 : 0);
	}
	return ~crc;
}

static std::string guid(const uint8_t* b)
{
	char text[40];
	snprintf(text, sizeof(text), "%08X-%04X-%04X-%02X%02X-%02X%02X%02X%02X%02X%02X", little<uint32_t>(b), little<uint16_t>(b + 4),
		little<uint16_t>(b + 6), b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]);
	return text;
}

// 36 UTF-16 units. (A lone half of a pair becomes the replacement character)
static std::string guidName(const uint8_t* bytes)
{
	std::string name;
	for (int i = 0; i < 36; i++)
	{
		uint32_t c = little<uint16_t>(bytes + 2 * i);
		if (c == 0)
			break;
		if (c >= 0xd800 && c < 0xe000)
		{
			uint32_t low = c < 0xdc00 && i + 1 < 36 ? little<uint16_t>(bytes + 2 * i + 2) : 0;
			if (low >= 0xdc00 && low < 0xe000)
			{
				c = 0x10000 + ((c - 0xd800) << 10) + (low - 0xdc00);
				i++;
			}
			else
				c = 0xfffd;
		}
		if (c < 0x80)
			name += (char) c;
		else if (c < 0x800)
			name += { (char) (0xc0 | c >> 6), (char) (0x80 | (c & 63)) };
		else if (c < 0x10000)
			name += { (char) (0xe0 | c >> 12), (char) (0x80 | (c >> 6 & 63)), (char) (0x80 | (c & 63)) };
		else
			name += { (char) (0xf0 | c >> 18), (char) (0x80 | (c >> 12 & 63)), (char) (0x80 | (c >> 6 & 63)), (char) (0x80 | (c & 63)) };
	}
	return name;
}

static bool readGuidMap(int file, uint64_t size, uint32_t blockSize, DiskPartitions& disk)
{
	std::vector<uint8_t> header, entries;
	if (!readAt(file, blockSize, 512, size, header) || memcmp(header.data(), "EFI PART", 8) != 0)
		return false;
	const uint32_t headerSize = little<uint32_t>(&header[12]), headerSum = little<uint32_t>(&header[16]);
	const uint32_t count = little<uint32_t>(&header[80]), entrySize = little<uint32_t>(&header[84]);
	const uint64_t entriesAt = little<uint64_t>(&header[72]), blocks = size / blockSize;
	if (headerSize < 92 || headerSize > 512 || entrySize < 128 || entrySize > 4096 || count > 1024 || entriesAt >= blocks)
		return false;
	memset(&header[16], 0, 4);
	if (crc32(header.data(), headerSize) != headerSum || !readAt(file, entriesAt * blockSize, (uint64_t) count * entrySize, size, entries)
		|| crc32(entries.data(), entries.size()) != little<uint32_t>(&header[88]))
		return false;

	static const uint8_t unused[16] = {};
	disk.uuid = guid(&header[56]);
	for (uint32_t i = 0; i < count; i++)
	{
		const uint8_t* entry = &entries[(size_t) i * entrySize];
		const uint64_t first = little<uint64_t>(entry + 32), last = little<uint64_t>(entry + 40);
		if (memcmp(entry, unused, 16) == 0 || first > last || last >= blocks)
			continue;
		disk.partitions.push_back({ (int) i + 1, first * blockSize, (last - first + 1) * blockSize, guidName(entry + 56), guid(entry),
			guid(entry + 16), little<uint64_t>(entry + 48) });
	}
	disk.scheme = DiskPartitions::Guid;
	return true;
}

static bool readAppleMap(int file, uint64_t size, DiskPartitions& disk)
{
	std::vector<uint8_t> block;
	if (!readAt(file, 0, 512, size, block))
		return false;
	// (a hybrid of a CD has two maps of the same partitions, in blocks of 2048 bytes as its first block says, and of 512: a Mac takes the latter)
	uint32_t mapBlock = block[0] == 'E' && block[1] == 'R' ? block[2] << 8 | block[3] : 512;
	if (!readAt(file, 512, 512, size, block))
		return false;
	if (mapBlock < 512 || mapBlock > 4096 || mapBlock % 512 != 0 || (block[0] == 'P' && block[1] == 'M'))
		mapBlock = 512;

	uint32_t count = 1;
	for (uint32_t i = 1; i <= count; i++)
	{
		if (!readAt(file, (uint64_t) i * mapBlock, 512, size, block) || block[0] != 'P' || block[1] != 'M')
			return false;
		if (i == 1)
			count = big(&block[4]);
		if (count == 0 || count > 256)
			return false;
		const uint64_t base = (uint64_t) big(&block[8]) * mapBlock, length = (uint64_t) big(&block[12]) * mapBlock;
		const std::string name((const char*) &block[16], strnlen((const char*) &block[16], 32));
		const std::string content((const char*) &block[48], strnlen((const char*) &block[48], 32));
		if (length == 0 || base > size || length > size - base || content == "Apple_Free" || content == "Apple_Void")
			continue;
		disk.partitions.push_back({ (int) i, base, length, name, content, "", 0 });
	}
	disk.scheme = DiskPartitions::Apple;
	return true;
}

// A few that share the disk, not many that each claim all of it
static bool plausible(const DiskPartitions& disk, uint64_t size)
{
	uint64_t left = size;
	for (const DiskPartitions::Partition& partition : disk.partitions)
	{
		if (partition.size > left)
			return false;
		left -= partition.size;
	}
	return disk.partitions.size() <= 128;
}

DiskPartitions DiskPartitions::read(int file, uint64_t size, uint32_t blockSize)
{
	DiskPartitions disk;
	if (readGuidMap(file, size, blockSize, disk) && plausible(disk, size))
		return disk;
	disk = DiskPartitions();
	if (readAppleMap(file, size, disk) && plausible(disk, size))
		return disk;
	return DiskPartitions();
}
