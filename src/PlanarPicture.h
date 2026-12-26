/*
 * This file is part of Darling.
 *
 * Copyright (C) 2026 Lubos Dolezel
 *
 * Darling is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * Darling is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with Darling.  If not, see <http://www.gnu.org/licenses/>.
 */

#ifndef IOKITD_PLANAR_PICTURE_H
#define IOKITD_PLANAR_PICTURE_H
#include <math.h>
#include <stdint.h>
#include <vector>

// A two-plane picture (luma, and Cb beside Cr in a smaller plane) as a GPU's shaders read it through one texture. All
// of this was measured on a Mac, with a shader that reads known samples:
//
// - Every format smooths the chroma between its samples, which lie in the middle of the luma samples they cover, even
//   where the texture is read without filtering.
// - Formats 540 to 543 give the samples as they are: Cr, Y, Cb as red, green, blue.
// - Formats 500 to 507 give RGB, by BT.601's matrix whatever matrix the surface says it has (who draws a BT.709 video
//   corrects for that). 520 to 527 do too, and take the result as sRGB, which a shader reads as linear.
struct PlanarPicture
{
	const uint8_t* luma;
	const uint8_t* chroma;
	uint64_t width, height, lumaPerRow;
	uint64_t chromaWidth, chromaHeight, chromaPerRow;
	uint32_t element;    // bytes a sample: 1, or 2 with ten bits at the top
	uint32_t format;     // the texture's
	bool fullRange;      // luma from 0 to 255 and not from 16 to 235

	static bool isFullRange(uint32_t surfaceFormat)
	{
		switch (surfaceFormat)
		{
		case '420f': case '422f': case '444f': case 'xf20': case 'xf22': case 'xf44':
			return true;
		}
		return false;
	}

	bool converted() const { return format >= 500 && format < 540; }
	bool linear() const { return format >= 520 && format < 540; }

	// Row y, four 16-bit components a pixel
	void row(uint64_t y, uint16_t* to)
	{
		const float most = element == 1 ? 255 : 1023;
		// (where a luma sample's middle is among the chroma's)
		float at = (y + 0.5f) * chromaHeight / height - 0.5f;
		at = at < 0 ? 0 : at;
		uint64_t above = (uint64_t) at, below = above + 1 < chromaHeight ? above + 1 : above;
		const float down = at - above;
		m_cb.resize(chromaWidth), m_cr.resize(chromaWidth);
		for (uint64_t x = 0; x < chromaWidth; x++)
		{
			m_cb[x] = sample(chroma + above * chromaPerRow, 2 * x) * (1 - down) + sample(chroma + below * chromaPerRow, 2 * x) * down;
			m_cr[x] = sample(chroma + above * chromaPerRow, 2 * x + 1) * (1 - down) + sample(chroma + below * chromaPerRow, 2 * x + 1) * down;
		}
		if (m_left.size() != width)
		{
			m_left.resize(width), m_across.resize(width);
			for (uint64_t x = 0; x < width; x++)
			{
				float at = (x + 0.5f) * chromaWidth / width - 0.5f;
				at = at < 0 ? 0 : at;
				m_left[x] = (uint32_t) at, m_across[x] = at - m_left[x];
			}
		}
		const float unit = element == 1 ? 1 : 4; // (a step of eight bits, in the samples' own)
		const float black = fullRange ? 0 : 16 * unit, lumaRange = fullRange ? most : 219 * unit;
		const float middle = 128 * unit, chromaRange = fullRange ? 256 * unit : 224 * unit;
		const uint8_t* lumaRow = luma + y * lumaPerRow;
		for (uint64_t x = 0; x < width; x++, to += 4)
		{
			const uint64_t left = m_left[x], right = left + 1 < chromaWidth ? left + 1 : left;
			const float across = m_across[x];
			const float cb = m_cb[left] * (1 - across) + m_cb[right] * across;
			const float cr = m_cr[left] * (1 - across) + m_cr[right] * across;
			const float value = sample(lumaRow, x);
			to[3] = 0xffff;
			if (!converted())
			{
				to[0] = packed(cr / most), to[1] = packed(value / most), to[2] = packed(cb / most);
				continue;
			}
			const float grey = (value - black) / lumaRange, blue = (cb - middle) / chromaRange, red = (cr - middle) / chromaRange;
			to[0] = packed(grey + 1.402f * red);
			to[1] = packed(grey - 0.344136f * blue - 0.714136f * red);
			to[2] = packed(grey + 1.772f * blue);
			if (linear())
				for (int i = 0; i < 3; i++)
					to[i] = decoded(to[i]);
		}
	}

	// its own
	std::vector<float> m_cb = {}, m_cr = {}, m_across = {};
	std::vector<uint32_t> m_left = {};

	float sample(const uint8_t* row, uint64_t x) const { return element == 1 ? row[x] : ((const uint16_t*) row)[x] >> 6; }
	static uint16_t packed(float value) { return value <= 0 ? 0 : value >= 1 ? 0xffff : (uint16_t) (value * 65535 + 0.5f); }
	// (from sRGB's curve to light)
	static uint16_t decoded(uint16_t value)
	{
		static const std::vector<uint16_t> table = [] {
			std::vector<uint16_t> made(65536);
			for (uint32_t i = 0; i < 65536; i++)
			{
				const float v = i / 65535.0f;
				made[i] = packed(v <= 0.04045f ? v / 12.92f : powf((v + 0.055f) / 1.055f, 2.4f));
			}
			return made;
		}();
		return table[value];
	}
};

#endif
