#pragma once
#include <stdint.h>
typedef struct { double x,y,width,height; } TPRect;
// Returns full light card faces; thin borders of purple backs are excluded.
// Rectangles are normalized top-left image coordinates. -1 means invalid input/allocation/overflow.
int TPFindFaces(const uint8_t *rgba,int width,int height,TPRect region,double cardWidth,double cardHeight,TPRect *faces,int capacity);
