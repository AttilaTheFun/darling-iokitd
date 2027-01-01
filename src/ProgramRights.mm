#include "ProgramRights.h"
#include "iokitDispatch.h"
#include <fcntl.h>
#include <sys/types.h>
#include <unistd.h>
#include <CommonCrypto/CommonDigest.h>
#include <cstdint>
#include <cstring>
#include <vector>
#import <Foundation/Foundation.h>

extern pid_t g_iokitCurrentCallerPID;
extern "C" int __darling_program_open_as_started(int pid, uint8_t hash[32], bool* said); // libsystem_kernel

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

// The hash of a code directory, or of what it signs (type: as it says at byte 37)
static void hashOf(uint8_t type, const uint8_t* data, uint32_t length, uint8_t hash[32])
{
	if (type == 1)
		CC_SHA1(data, length, hash);
	else
		CC_SHA256(data, length, hash);
}

// The property list in the file's signature. The file may be anybody's, and written to while the program runs: every length is
// checked, and the list counts only when the code directory has the hash it had as the program started (asStarted) and gives the
// list's own hash. It is all of one reading of the file.
static std::vector<uint8_t> entitlementsOf(int fd, const uint8_t* asStarted)
{
	static const uint32_t Most = 1 << 20, MostOfSignature = 0x1100000;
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
	uint8_t head[8];
	if (!signature || !readAt(fd, signature, head, sizeof(head)) || big(head) != 0xfade0cc0 || big(head + 4) < 12 || big(head + 4) > MostOfSignature)
		return none;
	std::vector<uint8_t> whole(big(head + 4));
	if (!readAt(fd, signature, whole.data(), whole.size()))
		return none;
	const uint8_t* directory = nullptr;
	const uint8_t* list = nullptr;
	for (uint64_t i = 0; i < big(&whole[8]) && i < 32 && 12 + 8 * (i + 1) <= whole.size(); i++)
	{
		const uint64_t at = big(&whole[12 + 8 * i + 4]);
		if (at + 8 > whole.size() || big(&whole[at + 4]) < 8 || at + big(&whole[at + 4]) > whole.size())
			continue;
		if (!directory && big(&whole[at]) == 0xfade0c02)
			directory = &whole[at];
		if (!list && big(&whole[at]) == 0xfade7171)
			list = &whole[at];
	}
	if (!list || big(list + 4) <= 8 || big(list + 4) > Most)
		return none;
	if (!directory || big(directory + 4) < 44)
		return none;
	uint8_t hash[32] = { 0 };
	hashOf(directory[37], directory, big(directory + 4), hash);
	if (memcmp(hash, asStarted, sizeof(hash)) != 0)
		return none;
	const uint32_t hashes = big(directory + 16), each = directory[36];
	if (each < 20 || each > 32 || big(directory + 24) < 5 || hashes < 44 + 5 * each || hashes > big(directory + 4))
		return none;
	hashOf(directory[37], list, big(list + 4), hash);
	if (memcmp(hash, directory + hashes - 5 * each, each) != 0)
		return none;
	return std::vector<uint8_t>(list + 8, list + big(list + 4));
}

bool callerIsEntitled(const char* name)
{
	uint8_t hash[32] = { 0 };
	bool said = false;
	const int fd = __darling_program_open_as_started(g_iokitCurrentCallerPID, hash, &said);
	if (fd < 0)
		return false;
	// (a program whose loader said no file has none. The hash is zeros, which no directory has, for a program without a signature
	// and for one whose file was opened for writing since it started)
	const std::vector<uint8_t> list = said ? entitlementsOf(fd, hash) : std::vector<uint8_t>();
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
