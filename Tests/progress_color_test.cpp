#include "ProgressColor.h"
#include <cassert>

int main() {
    using namespace YTKACEProgress;
    assert(styleAfterPick(Default, false) == Solid);
    assert(styleAfterPick(Solid, false) == Solid);
    assert(styleAfterPick(Gradient, false) == Gradient);
    for (int style : {Default, Solid, Gradient})
        assert(styleAfterPick(style, true) == Gradient);
    assert(rgbByte(-0.19) == 0);
    assert(rgbByte(1.08) == 255);
    assert(rgbByte(0.5) == 128);
    for (unsigned int i = 0; i <= 255; ++i)
        assert(rgbByte(i / 255.0) == i);
}
