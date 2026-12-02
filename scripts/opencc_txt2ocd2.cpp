// #55: convert an OpenCC text dictionary (.txt) to .ocd2 with the OpenCC code that
// is statically linked into the bundled librime, the same steps as
// `opencc_dict -f text -t ocd2`, so the data format always matches the library.
// Built and run by scripts/prepare_opencc_data.py; not part of the app.
#include <cstdio>
#include <memory>
namespace opencc {
class Dict;
class TextDict { public: static std::shared_ptr<TextDict> NewFromFile(FILE *fp); };
class MarisaDict {
public:
  static std::shared_ptr<MarisaDict> NewFromDict(const Dict &dict);
  void SerializeToFile(FILE *fp) const;
};
}
int main(int argc, char **argv) {
  if (argc != 3) { std::fprintf(stderr, "usage: %s input.txt output.ocd2\n", argv[0]); return 2; }
  FILE *in = std::fopen(argv[1], "r");
  if (!in) { std::perror(argv[1]); return 1; }
  auto text = opencc::TextDict::NewFromFile(in);
  std::fclose(in);
  // TextDict's first base class is Dict (TextDict : public Dict, public SerializableDict).
  auto marisa = opencc::MarisaDict::NewFromDict(*reinterpret_cast<const opencc::Dict *>(text.get()));
  FILE *out = std::fopen(argv[2], "wb");
  if (!out) { std::perror(argv[2]); return 1; }
  marisa->SerializeToFile(out);
  return std::fclose(out) == 0 ? 0 : 1;
}
