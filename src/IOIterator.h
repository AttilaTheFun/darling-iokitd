/*
 This file is part of Darling.

 Copyright (C) 2020 Lubos Dolezel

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

#ifndef IOKITD_IOITERATOR_H
#define IOKITD_IOITERATOR_H
#include "IOObject.h"
#include <vector>

// It holds its objects: a disk that went away is still there for whoever is told that it did
class IOIterator : public IOObject
{
public:
	IOIterator(const std::vector<IOObject*>& objects);
	~IOIterator() override;

	const char* className() const override;

	virtual void reset();
	virtual IOObject* next();

	// Adds an object the client has not seen yet. Objects already returned
	// by next() stay behind the iteration position.
	void append(IOObject* object);
	// Drops an object that was not returned yet; it is gone before the client asks.
	void remove(IOObject* object);
protected:
	// The next one, which the iterator then holds no longer
	IOObject* take();
private:
	std::vector<IOObject*> m_objects;
	int m_pos = 0;
};

#endif

