/*
 This file is part of Darling.

 Copyright (C) 2026 Lubos Dolezel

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

#include "iokitDispatch.h"
#include "NotificationRequests.h"
#include <IOKit/IOReturn.h>
#include <IOKit/OSMessageNotification.h>
#include <cstring>
#include <cstddef>

extern "C" {
#include "iokitmig32Server.h"
#include "iokitdarlingServer.h"

// The 64-bit subsystem. Its generated header is not included here because it
// declares the same request types as the 32-bit one.
boolean_t iokit_server(mach_msg_header_t* request, mach_msg_header_t* reply);
}

boolean_t iokitDispatch(mach_msg_header_t* request, mach_msg_header_t* reply)
{
	g_iokitReplyPort = request->msgh_remote_port;
	return iokit32_server(request, reply) || iokitdarling_server(request, reply) || iokit_server(request, reply);
}

mach_port_t g_iokitReplyPort;

IOReturn iokitSendMethodReply(mach_port_t port, IOReturn result, const void* structure, uint32_t structureSize)
{
	// (as MIG packs it: the array takes the room it needs, the counts follow)
	struct Reply { mach_msg_header_t head; NDR_record_t ndr; kern_return_t result; uint32_t structureCount; char rest[4096 + 16]; } reply;
	if (structureSize > 4096)
		return kIOReturnBadArgument;
	std::memset(&reply, 0, sizeof(reply));
	uint32_t room = (structureSize + 3) & ~3u;
	reply.head.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0);
	reply.head.msgh_remote_port = port;
	reply.head.msgh_id = 2865 + 100; // io_connect_method's reply
	reply.head.msgh_size = result == kIOReturnSuccess ? offsetof(Reply, rest) + room + 4 /* no scalars */ + 8 /* nothing out of line */ : offsetof(Reply, structureCount);
	reply.ndr = NDR_record;
	reply.result = result;
	if (result == kIOReturnSuccess)
	{
		reply.structureCount = structureSize;
		std::memcpy(reply.rest, structure, structureSize);
	}
	kern_return_t kr = mach_msg(&reply.head, MACH_SEND_MSG | MACH_SEND_TIMEOUT, reply.head.msgh_size, 0, MACH_PORT_NULL, 0, MACH_PORT_NULL);
	if (kr != KERN_SUCCESS)
		mach_msg_destroy(&reply.head);
	return kr;
}

kern_return_t is32_io_service_add_notification_bin
(
	mach_port_t master_port,
	io_name_t notification_type,
	io_struct_inband_t matching,
	mach_msg_type_number_t matchingCnt,
	mach_port_t wake_port,
	io_async_ref32_t reference,
	mach_msg_type_number_t referenceCnt,
	mach_port_t *notification
)
{
	if (referenceCnt > kOSAsyncRefCount)
	{
		*notification = MACH_PORT_NULL;
		return kIOReturnBadArgument;
	}

	OSAsyncReference zreference = {};
	std::memcpy(zreference, reference, referenceCnt * sizeof(zreference[0]));

	return iokitAddServiceNotification(notification_type, matching, matchingCnt, wake_port,
		zreference, sizeof(zreference), false, notification);
}

kern_return_t is32_io_service_add_notification_ool
(
	mach_port_t master_port,
	io_name_t notification_type,
	io_buf_ptr_t matching,
	mach_msg_type_number_t matchingCnt,
	mach_port_t wake_port,
	io_async_ref32_t reference,
	mach_msg_type_number_t referenceCnt,
	kern_return_t *result,
	mach_port_t *notification
)
{
	// The MIG stub has refused a reference longer than the array before this runs.
	OSAsyncReference zreference = {};
	std::memcpy(zreference, reference, referenceCnt * sizeof(zreference[0]));

	return iokitAddServiceNotificationOutOfLine(notification_type, matching, matchingCnt, wake_port,
		zreference, sizeof(zreference), false, result, notification);
}

kern_return_t is32_io_service_add_interest_notification
(
	mach_port_t service,
	io_name_t type_of_interest,
	mach_port_t wake_port,
	io_async_ref32_t reference,
	mach_msg_type_number_t referenceCnt,
	mach_port_t *notification
)
{
	if (referenceCnt > kOSAsyncRefCount)
	{
		*notification = MACH_PORT_NULL;
		return kIOReturnBadArgument;
	}

	OSAsyncReference zreference = {};
	std::memcpy(zreference, reference, referenceCnt * sizeof(zreference[0]));

	return iokitAddInterestNotification(service, type_of_interest, wake_port, zreference,
		sizeof(zreference), false, notification);
}
