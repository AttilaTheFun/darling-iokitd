// A key store for tests: the service that macOS' newer keychain has its keys wrapped by. A Mac's hardware does that; here it is this
// process. The keys are made when it starts, are only in its memory, and are gone with it: what was kept with them can't be read after
// the next start of macOS. IT PROTECTS NOTHING: whoever may read this process's memory has them.
//
// It wraps and unwraps for those programs of the system's that may ask on a Mac, by their signature, and says the state of the
// user's keys: unlocked, always. What isn't known here is refused, and said in the log.
#include "IOUserClient.h"
#include "ProgramRights.h"
#include "ServiceRegistry.h"
#include "iokitd.h"
#include <IOKit/IOKitKeys.h>
#include <CommonCrypto/CommonCryptor.h>
#include <sys/random.h>
#include <array>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <set>
#include <string>
#include <utility>
#include <vector>
#import <Foundation/Foundation.h>

namespace
{

typedef std::vector<uint8_t> Bytes;
typedef std::array<uint8_t, 32> Key;

const int64_t User = 501; // who is at the console: juicebox's macOS has the one
const int64_t UsersBag = -3; // the bag of whoever is at the console, and the same by its user:
const int64_t UsersBagByName = -User;
const int64_t DeviceBag = -1, OtherBag = -6;
const uint64_t OpenClass = 13; // any program may use it, for itself
const size_t WrappedSize = 40; // a key of 32 bytes, and 8 that say whether it was changed
const uint32_t UnlockedState = 0x06000004; // no passcode, unlocked since the start
const IOReturn NotTheKey = (IOReturn) 0xe007c013; // changed, or wrapped with another

// ---- DER, as far as the answers need it
Bytes element(uint8_t tag, const Bytes& content)
{
	Bytes all = { tag };
	if (content.size() >= 128)
		all.push_back(0x81); // (none is longer than 255)
	all.push_back((uint8_t) content.size());
	all.insert(all.end(), content.begin(), content.end());
	return all;
}

Bytes number(int64_t value)
{
	Bytes content;
	int shift = 56;
	while (shift > 0 && (value >> (shift - 1) == 0 || value >> (shift - 1) == -1))
		shift -= 8;
	for (; shift >= 0; shift -= 8)
		content.push_back((uint8_t) (value >> shift));
	return element(0x02, content);
}

Bytes entry(const char* name, const Bytes& value)
{
	Bytes both = element(0x0c, Bytes(name, name + strlen(name)));
	both.insert(both.end(), value.begin(), value.end());
	return element(0x30, both);
}

Bytes list(std::initializer_list<Bytes> entries)
{
	Bytes all;
	for (const Bytes& one : entries)
		all.insert(all.end(), one.begin(), one.end());
	return element(0x31, all);
}

// ---- the keys
class Keys
{
public:
	Keys()
	{
		m_works = exampleHolds() && fill(m_bag) && fill(m_group);
		if (!m_works)
			fprintf(stderr, "iokitd: key store: no random numbers, or a cipher that is wrong: it wraps nothing\n");
	}

	bool works() const { return m_works; }
	Bytes bag() const { return element(0x04, Bytes(m_bag.begin(), m_bag.begin() + 16)); }
	Bytes group() const { return element(0x04, Bytes(m_group.begin(), m_group.begin() + 16)); }

	bool wrap(int64_t bag, uint64_t keyClass, const uint8_t* key, uint8_t* wrapped)
	{
		const Key* with = keyOf(bag, keyClass);
		return with && wrapWith(*with, key, wrapped);
	}

	bool unwrap(int64_t bag, uint64_t keyClass, const uint8_t* wrapped, uint8_t* key)
	{
		const Key* with = keyOf(bag, keyClass);
		return with && unwrapWith(*with, wrapped, key);
	}

private:
	static bool fill(Key& key) { return getentropy(key.data(), key.size()) == 0; }

	static bool cipher(CCOperation operation, const Key& with, uint8_t* block)
	{
		uint8_t out[kCCBlockSizeAES128];
		size_t size = 0;
		const bool done = CCCrypt(operation, kCCAlgorithmAES, kCCOptionECBMode, with.data(), with.size(), NULL, block, sizeof(out), out, sizeof(out), &size) == kCCSuccess
			&& size == sizeof(out);
		memcpy(block, out, sizeof(out));
		return done;
	}

	// RFC 3394 (Darling's CCSymmetricKeyWrap answers without having done anything)
	static bool wrapWith(const Key& with, const uint8_t* key, uint8_t* wrapped)
	{
		uint8_t block[16];
		memset(block, 0xa6, 8);
		memmove(wrapped + 8, key, sizeof(Key));
		for (uint8_t step = 1; step <= 6 * 4; step++)
		{
			uint8_t* part = wrapped + 8 + (step - 1) % 4 * 8;
			memcpy(block + 8, part, 8);
			if (!cipher(kCCEncrypt, with, block))
				return false;
			block[7] ^= step;
			memcpy(part, block + 8, 8);
		}
		memcpy(wrapped, block, 8);
		return true;
	}

	static bool unwrapWith(const Key& with, const uint8_t* wrapped, uint8_t* key)
	{
		uint8_t block[16], wrong = 0;
		memcpy(block, wrapped, 8);
		memmove(key, wrapped + 8, sizeof(Key));
		for (uint8_t step = 6 * 4; step >= 1; step--)
		{
			uint8_t* part = key + (step - 1) % 4 * 8;
			block[7] ^= step;
			memcpy(block + 8, part, 8);
			if (!cipher(kCCDecrypt, with, block))
				return false;
			memcpy(part, block + 8, 8);
		}
		for (int i = 0; i < 8; i++)
			wrong |= block[i] ^ 0xa6;
		return !wrong;
	}

	// A key of its own for each bag and class
	const Key* keyOf(int64_t bag, uint64_t keyClass)
	{
		if (!m_works)
			return nullptr;
		const auto which = std::make_pair(bag, keyClass);
		auto found = m_keys.find(which);
		if (found != m_keys.end())
			return &found->second;
		Key made;
		return fill(made) ? &(m_keys[which] = made) : nullptr;
	}

	// The example of RFC 3394, 4.6, there and back, and once with a bit changed
	static bool exampleHolds()
	{
		static const uint8_t expected[WrappedSize] = { 0x28, 0xC9, 0xF4, 0x04, 0xC4, 0xB8, 0x10, 0xF4, 0xCB, 0xCC, 0xB3, 0x5C, 0xFB, 0x87, 0xF8, 0x26, 0x3F, 0x57, 0x86, 0xE2,
			0xD8, 0x0E, 0xD3, 0x26, 0xCB, 0xC7, 0xF0, 0xE7, 0x1A, 0x99, 0xF4, 0x3B, 0xFB, 0x98, 0x8B, 0x9B, 0x7A, 0x02, 0xDD, 0x21 };
		Key with, key, back;
		for (size_t i = 0; i < with.size(); i++)
			with[i] = (uint8_t) i, key[i] = (uint8_t) (i < 16 ? i * 0x11 : i - 16);
		uint8_t wrapped[WrappedSize];
		if (!wrapWith(with, key.data(), wrapped) || memcmp(wrapped, expected, sizeof(expected)) != 0 || !unwrapWith(with, wrapped, back.data()) || back != key)
			return false;
		wrapped[20] ^= 1;
		return !unwrapWith(with, wrapped, back.data());
	}

	bool m_works;
	Key m_bag, m_group;
	std::map<std::pair<int64_t, uint64_t>, Key> m_keys;
};

Keys& keys()
{
	static Keys* all = new Keys;
	return *all;
}

IOReturn unknown(const char* what, int64_t which)
{
	static std::set<std::string> said; // (once each, and no more than so many: anybody may ask)
	if (said.size() < 200 && said.insert(what + std::to_string(which)).second)
		fprintf(stderr, "iokitd: key store: %s %lld isn't known here: refused\n", what, (long long) which);
	return kIOReturnUnsupported;
}

// ---- the calls
class KeyStoreClient : public IOUserClient
{
public:
	const char* className() const override { return "AppleKeyStoreUserClient"; }
	NSDictionary* matchingDictionary() override { return @{}; }
	IOExternalMethod* getExternalMethodForIndex(UInt32 index) override { return nullptr; }

	IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments* a) override
	{
		const IOReturn result = answer(selector, a);
		if (getenv("IOKITD_TRACE")) // (never the bytes: they are keys)
			fprintf(stderr, "iokitd: key store: process %d, method %u (%lld, %lld), %u bytes = 0x%x\n", (int) g_iokitCurrentCallerPID, selector,
				(long long) (a->scalarInputCount > 0 ? a->scalarInput[0] : 0), (long long) (a->scalarInputCount > 1 ? a->scalarInput[1] : 0), a->structureInputSize, result);
		return result;
	}

private:
	static IOReturn say(const Bytes& what, IOExternalMethodArguments* a)
	{
		if (!a->structureOutput || a->structureOutputSize < what.size())
			return kIOReturnBadArgument;
		memcpy(a->structureOutput, what.data(), what.size());
		a->structureOutputSize = (uint32_t) what.size();
		return kIOReturnSuccess;
	}

	IOReturn answer(uint32_t selector, IOExternalMethodArguments* a)
	{
		enum { Start = 0, LockState = 7, Wrap = 10, Unwrap = 11, WhoseBag = 14, State = 17, Settings = 31, StateAgain = 35 };
		if (selector == Start)
			return kIOReturnSuccess;
		const uint32_t needed = selector == Wrap || selector == Unwrap ? 2 : 1;
		const int64_t bag = a->scalarInputCount > 0 ? (int64_t) a->scalarInput[0] : 0;
		const bool users = bag == UsersBag || bag == UsersBagByName;
		switch (selector)
		{
			case LockState: case Wrap: case Unwrap: case WhoseBag: case State: case Settings: case StateAgain:
				if (a->scalarInputCount != needed)
					return kIOReturnBadArgument;
				break;
			default:
				return unknown("method", selector);
		}
		switch (selector)
		{
			case LockState:
				if (!users)
					return kIOReturnNotFound;
				if (a->scalarOutputCount < 1)
					return kIOReturnBadArgument;
				a->scalarOutput[0] = UnlockedState;
				a->scalarOutputCount = 1;
				return kIOReturnSuccess;
			case State: case StateAgain:
				return !users ? kIOReturnNotFound : say(list({ entry("bh", number(-User)), entry("mua", number(11)), entry("sb", number(0)), entry("sfa", number(0)),
					entry("sgs", number(0)), entry("sls", number(0)), entry("sms", number(0)), entry("srcd", number(0)), entry("ss", number(UnlockedState)),
					entry("uuuid", keys().bag()) }), a);
			case Settings:
				if (bag != UsersBag)
					return bag == UsersBagByName || (bag < -1 && bag > -16) ? kIOReturnBadArgument : kIOReturnNotFound;
				return say(list({ entry("bd", number(5)), entry("cf", number(1)), entry("cpg", number(0)), entry("epp", number(604800)), entry("etp", number(172800)),
					entry("gp", number(0x7fffffff)), entry("guuid", keys().group()), entry("mua", number(11)), entry("uuuid", keys().bag()) }), a);
			case WhoseBag:
				if (bag != UsersBag && bag != User)
					return bag > 0 ? kIOReturnNotFound : kIOReturnBadArgument;
				if (a->scalarOutputCount < 1)
					return kIOReturnBadArgument;
				a->scalarOutput[0] = (uint64_t) UsersBagByName;
				a->scalarOutputCount = 1;
				return kIOReturnSuccess;
			default:
				return wrap(selector == Wrap, bag, a->scalarInput[1], a);
		}
	}

	static IOReturn wrap(bool wrapping, int64_t bag, uint64_t keyClass, IOExternalMethodArguments* a)
	{
		if (keyClass != OpenClass)
		{
			if (!callerIsEntitled("com.apple.keystore.access-keychain-keys"))
			{
				if (bag == DeviceBag && (keyClass <= 5 || keyClass == 17))
					return keyClass ? kIOReturnNotFound : kIOReturnError;
				return bag == OtherBag ? kIOReturnBadArgument : kIOReturnNotPermitted;
			}
			// (the user's: each of the keychain's kinds of item has one)
			if ((bag != UsersBag && bag != UsersBagByName) || keyClass < 6 || keyClass > 12)
				return unknown(bag == UsersBag || bag == UsersBagByName ? "class" : "a class of the bag", bag == UsersBag || bag == UsersBagByName ? (int64_t) keyClass : bag);
		}
		else if (bag != UsersBag && bag != UsersBagByName && bag != DeviceBag && bag != OtherBag)
			return kIOReturnNotFound;
		if (bag == UsersBagByName)
			bag = UsersBag;
		const size_t from = wrapping ? sizeof(Key) : WrappedSize, to = wrapping ? WrappedSize : sizeof(Key);
		if (!a->structureInput || a->structureInputSize != from || !a->structureOutput || a->structureOutputSize < to || (wrapping && a->scalarOutputCount < 1))
			return kIOReturnBadArgument;
		uint8_t* out = (uint8_t*) a->structureOutput;
		const uint8_t* in = (const uint8_t*) a->structureInput;
		if (!(wrapping ? keys().wrap(bag, keyClass, in, out) : keys().unwrap(bag, keyClass, in, out)))
		{
			memset(out, 0, to);
			return NotTheKey;
		}
		a->structureOutputSize = (uint32_t) to;
		if (wrapping)
		{
			a->scalarOutput[0] = keyClass;
			a->scalarOutputCount = 1;
		}
		return kIOReturnSuccess;
	}
};

class KeyStore : public IOService
{
public:
	const char* className() const override { return "AppleKeyStore"; }
	NSDictionary* matchingDictionary() override { return @{ @"IOProviderClass": @"AppleKeyStore", @"IOClass": @"AppleKeyStore" }; }
	NSDictionary* getProperties() override { return @{ @"IOClass": @"AppleKeyStore", @"IOMatchCategory": @"AppleKeyStore" }; }
	bool conformsTo(const char* name) override { return strcmp(name, "AppleKeyStore") == 0 || IOService::conformsTo(name); }

	IOReturn newUserClient(uint32_t type, IOUserClient** client) override
	{
		if (type != 0)
			return unknown("a connection of type", type);
		*client = new KeyStoreClient;
		return kIOReturnSuccess;
	}
};

}

void registerKeyStore(ServiceRegistry* registry, IORegistryEntry* resources)
{
	keys(); // (checked now, not at the first call)
	KeyStore* store = new KeyStore;
	registry->registerService(store);
	store->registerInPlane(kIOServicePlane, "AppleKeyStore", resources);
}
