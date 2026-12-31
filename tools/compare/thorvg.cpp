#include <algorithm>
#include <chrono>
#include <cmath>
#include <fstream>
#include <iostream>
#include <memory>
#include <thorvg.h>
#include <vector>

using namespace tvg;
void check(Result result) {
  if (result != Result::Success)
    throw std::runtime_error("ThorVG operation failed");
}

int main(int, char **argv) {
  std::ifstream file(argv[1], std::ios::binary);
  std::string svg((std::istreambuf_iterator<char>(file)), {});
  check(Initializer::init(0));
  uint32_t w, h;
  auto render = [&]() {
    std::vector<uint32_t> pixels;
    std::unique_ptr<SwCanvas> canvas(SwCanvas::gen());
    auto picture = Picture::gen();
    check(picture->load(svg.data(), svg.size(), "svg", nullptr, true));
    float width, height;
    check(picture->size(&width, &height));
    w = std::ceil(width);
    h = std::ceil(height);
    pixels.resize(size_t(w) * h);
    check(canvas->target(pixels.data(), w, w, h, ColorSpace::ABGR8888));
    check(canvas->add(picture));
    check(canvas->draw());
    check(canvas->sync());
    return pixels;
  };
  {
    auto pm = render();
    std::cout.write(reinterpret_cast<const char *>(pm.data()), pm.size() * 4)
        .flush();
  }
  using namespace std::chrono;
  int64_t times[7];
  for (auto &time : times) {
    auto start = steady_clock::now();
    int n = 0;
    do {
      render();
      n++;
      time = duration_cast<nanoseconds>(steady_clock::now() - start).count();
    } while (time < 10000000);
    time /= n;
  }
  std::sort(times, times + 7);
  std::cerr << w << " " << h << " " << times[3] << "\n";
  check(Initializer::term());
}
