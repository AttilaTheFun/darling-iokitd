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

#ifndef IOKITD_DISKPARTITIONS_H
#define IOKITD_DISKPARTITIONS_H
#include <cstdint>
#include <string>
#include <vector>

// How a disk is divided. The disk may be anybody's file: a map with anything wrong in it is no map.
struct DiskPartitions
{
	struct Partition
	{
		int number; // from 1: the 2 of disk4s2
		uint64_t base, size; // bytes
		std::string name, content, uuid; // (the last one only in a GUID partition map)
		uint64_t attributes;
	};

	enum { None, Guid, Apple } scheme = None;
	std::string uuid; // the disk's, in a GUID partition map
	std::vector<Partition> partitions;

	static DiskPartitions read(int file, uint64_t size, uint32_t blockSize);
};

#endif
