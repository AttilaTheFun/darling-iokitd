// What a texture over a two-plane picture gives a shader (src/PlanarPicture.h): raw samples or RGB by BT.601, video and
// full range, eight bits and ten, and chroma smoothed between its samples.
//   c++ -std=c++17 -o planar-picture-test tests/planar-picture-test.cpp && ./planar-picture-test
#include "../src/PlanarPicture.h"
#include <stdio.h>

static int failures;

static void one(const char* what, uint32_t format, uint32_t surface, uint32_t element, const uint8_t (&s)[3], float r, float g, float b)
{
	uint8_t luma[16], chroma[8];
	for (int i = 0; i < 16; i++)
		luma[i] = element == 1 ? s[0] : i % 2 ? s[0] : 0;
	for (int i = 0; i < 8; i++)
		chroma[i] = element == 1 ? s[1 + i % 2] : i % 2 ? s[1 + i / 2 % 2] : 0;
	PlanarPicture picture = { luma, chroma, 4, 2, 4 * element, 2, 1, 4 * element, element, format, PlanarPicture::isFullRange(surface) };
	uint16_t to[16];
	picture.row(1, to);
	for (int x = 0; x < 4; x++)
	{
		const float got[3] = { to[4 * x] / 257.0f, to[4 * x + 1] / 257.0f, to[4 * x + 2] / 257.0f };
		if (fabsf(got[0] - r) > 0.06f || fabsf(got[1] - g) > 0.06f || fabsf(got[2] - b) > 0.06f || to[4 * x + 3] != 0xffff)
		{
			printf("%s, pixel %d: %.2f %.2f %.2f, not %.2f %.2f %.2f\n", what, x, got[0], got[1], got[2], r, g, b);
			failures++;
		}
	}
}

int main()
{
	const uint8_t white[] = { 235, 128, 128 }, red[] = { 63, 102, 240 }, grey[] = { 126, 128, 128 };
	one("raw", 540, '420v', 1, red, 240, 63, 102);
	one("raw, ten bits", 543, 'x420', 2, red, 239.30f, 62.82f, 101.70f);
	one("white, video", 500, '420v', 1, white, 255, 255, 255);
	one("red, video", 500, '420v', 1, red, 233.48f, 0, 2.28f);
	one("red, video, ten bits", 505, 'x420', 2, red, 233.48f, 0, 2.28f);
	one("grey, full", 500, '420f', 1, grey, 126, 126, 126);
	one("red, full", 500, '420f', 1, red, 219.41f, 0, 17.11f);
	one("grey, full, ten bits", 505, 'xf20', 2, grey, 125.63f, 125.63f, 125.63f);
	one("grey, video, to light", 520, '420v', 1, grey, 55.15f, 55.15f, 55.15f);

	// two chroma samples over four of luma: a quarter and three quarters of the way between them
	uint8_t luma[4] = { 126, 126, 126, 126 }, chroma[4] = { 128, 100, 128, 156 };
	PlanarPicture picture = { luma, chroma, 4, 1, 4, 2, 1, 4, 1, 540, false };
	uint16_t to[16];
	picture.row(0, to);
	const float right[4] = { 100, 114, 142, 156 };
	for (int x = 0; x < 4; x++)
		if (fabsf(to[4 * x] / 257.0f - right[x]) > 0.01f)
			printf("chroma at %d: %.2f, not %.0f\n", x, to[4 * x] / 257.0f, right[x]), failures++;
	puts(failures ? "WRONG" : "right");
	return failures != 0;
}
