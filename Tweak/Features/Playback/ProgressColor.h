#pragma once

#include <algorithm>
#include <cmath>

namespace YTKACEProgress {
constexpr int Default = 0, Solid = 1, Gradient = 2;

// Editing the second stop always implies a gradient. Editing the first
// stop or the thumb should keep an existing gradient intact.
inline int styleAfterPick(long current, bool highlight) {
    return highlight || current == Gradient ? Gradient : Solid;
}

inline unsigned int rgbByte(double component) {
    return static_cast<unsigned int>(std::lround(std::clamp(component, 0.0, 1.0) * 255.0));
}
}
