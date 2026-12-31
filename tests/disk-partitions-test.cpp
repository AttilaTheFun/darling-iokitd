// The partition maps of disk images, good and damaged. On Linux:
//   clang++ -std=c++20 -g -O1 -fsanitize=address,undefined -Isrc -o /tmp/t tests/disk-partitions-test.cpp src/DiskPartitions.cpp && /tmp/t
#include "DiskPartitions.h"
#include <cstdio>
#include <cstring>
#include <random>
#include <unistd.h>

using Bytes = std::vector<uint8_t>;
static int file, wrong;
static constexpr size_t size = 1 << 20;

static void put(Bytes& disk, size_t at, uint64_t number, int bytes, bool bigEndian = false)
{
	for (int i = 0; i < bytes; i++)
		disk[at + (bigEndian ? bytes - 1 - i : i)] = (uint8_t) (number >> 8 * i);
}

static uint32_t sum(const uint8_t* bytes, size_t length)
{
	uint32_t crc = ~0u;
	while (length--)
	{
		crc ^= *bytes++;
		for (int bit = 0; bit < 8; bit++)
			crc = crc >> 1 ^ (crc & 1 ? 0xedb88320 : 0);
	}
	return ~crc;
}

static void sign(Bytes& disk)
{
	put(disk, 512 + 88, sum(&disk[1024], 128 * 128), 4);
	put(disk, 512 + 16, 0, 4);
	put(disk, 512 + 16, sum(&disk[512], 92), 4);
}

static Bytes guidDisk()
{
	Bytes disk(size);
	memcpy(&disk[512], "EFI PART", 8);
	put(disk, 512 + 12, 92, 4);
	put(disk, 512 + 72, 2, 8);
	put(disk, 512 + 80, 128, 4);
	put(disk, 512 + 84, 128, 4);
	for (int i = 0; i < 2; i++)
	{
		const size_t entry = 1024 + 128 * i;
		memset(&disk[entry], 0x11 * (i + 1), 32);
		put(disk, entry + 32, 40 + 1000 * i, 8);
		put(disk, entry + 40, 40 + 1000 * i + 799, 8);
		put(disk, entry + 56, 'a' + i, 2);
	}
	sign(disk);
	return disk;
}

static Bytes appleDisk()
{
	Bytes disk(size);
	memcpy(&disk[0], "ER\2", 3);
	const char* contents[] = { "Apple_partition_map", "Apple_Free", "Apple_HFS" };
	for (int i = 0; i < 3; i++)
	{
		const size_t entry = 512 * (i + 1);
		memcpy(&disk[entry], "PM", 2);
		put(disk, entry + 4, 3, 4, true);
		put(disk, entry + 8, i == 0 ? 1 : 100 * i, 4, true);
		put(disk, entry + 12, i == 0 ? 63 : 100, 4, true);
		strcpy((char*) &disk[entry + 16], "name");
		strcpy((char*) &disk[entry + 48], contents[i]);
	}
	return disk;
}

static DiskPartitions read(const Bytes& disk)
{
	if (ftruncate(file, 0) != 0 || pwrite(file, disk.data(), disk.size(), 0) != (ssize_t) disk.size())
		_exit(2);
	const DiskPartitions found = DiskPartitions::read(file, disk.size(), 512);
	uint64_t all = 0;
	for (const auto& partition : found.partitions)
	{
		if (partition.base > disk.size() || partition.size > disk.size() - partition.base)
			wrong++, printf("WRONG a partition past the end of the disk\n");
		all += partition.size;
	}
	if (all > disk.size() || found.partitions.size() > 128)
		wrong++, printf("WRONG more partitions than the disk holds\n");
	return found;
}

static void expect(const char* what, const Bytes& disk, int scheme, size_t count)
{
	const DiskPartitions found = read(disk);
	const bool right = found.scheme == scheme && found.partitions.size() == count;
	wrong += !right;
	printf("%s %s: %zu partitions\n", right ? "ok   " : "WRONG", what, found.partitions.size());
}

int main()
{
	char path[] = "/tmp/partitions.XXXXXX";
	file = mkstemp(path);
	unlink(path);

	const Bytes guid = guidDisk(), apple = appleDisk();
	Bytes disk;
	expect("a GUID partition map", guid, DiskPartitions::Guid, 2);
	expect("an Apple partition map, its free space left out", apple, DiskPartitions::Apple, 2);
	expect("no map", Bytes(size), DiskPartitions::None, 0);
	expect("an empty disk", {}, DiskPartitions::None, 0);
	disk = guid, disk.resize(1024);
	expect("GUID: cut short", disk, DiskPartitions::None, 0);
	disk = guid, disk[1024 + 40]++;
	expect("GUID: a wrong sum", disk, DiskPartitions::None, 0);
	disk = guid, put(disk, 512 + 80, ~0u, 4), sign(disk);
	expect("GUID: too many entries", disk, DiskPartitions::None, 0);
	disk = guid, put(disk, 512 + 72, ~0ull, 8), sign(disk);
	expect("GUID: entries past the end", disk, DiskPartitions::None, 0);
	disk = guid, put(disk, 1024 + 40, ~0ull, 8), sign(disk);
	expect("GUID: a partition past the end is left out", disk, DiskPartitions::Guid, 1);
	disk = guid, put(disk, 1024 + 32, 900, 8), sign(disk);
	expect("GUID: a partition that ends before it begins is left out", disk, DiskPartitions::Guid, 1);
	disk = guid;
	for (int i = 0; i < 128; i++)
		memcpy(&disk[1024 + 128 * i], &guid[1024], 128);
	sign(disk);
	expect("GUID: 128 partitions of one place", disk, DiskPartitions::None, 0);
	disk = apple, put(disk, 512 + 4, ~0u, 4, true);
	expect("Apple: too many entries", disk, DiskPartitions::None, 0);
	disk = apple, put(disk, 512 + 4, 200, 4, true);
	expect("Apple: entries that aren't there", disk, DiskPartitions::None, 0);
	disk = apple, put(disk, 1536 + 12, ~0u, 4, true);
	expect("Apple: a partition past the end is left out", disk, DiskPartitions::Apple, 1);
	disk = apple, memset(&disk[1536 + 16], 'x', 64);
	expect("Apple: names without an end", disk, DiskPartitions::Apple, 2);

	std::mt19937 random(1);
	int maps = 0;
	for (int round = 0; round < 20000; round++)
	{
		disk = round % 2 ? guid : apple;
		disk.resize(24576);
		for (int n = 1 + random() % 4; n > 0; n--)
			disk[random() % (round % 2 ? 1280 : 2048)] = (uint8_t) random();
		if (round % 2)
			sign(disk);
		maps += read(disk).scheme != DiskPartitions::None;
	}
	printf("ok    20000 maps with random damage, %d of them still maps\n", maps);
	return wrong != 0;
}
