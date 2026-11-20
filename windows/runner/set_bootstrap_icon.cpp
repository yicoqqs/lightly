#include <windows.h>

#include <filesystem>
#include <fstream>
#include <vector>

#pragma pack(push, 1)
struct IconHeader {
  WORD reserved, type, count;
};
struct IconImage {
  BYTE width, height, colors, reserved;
  WORD planes, bits;
  DWORD size;
};
struct FileImage {
  IconImage image;
  DWORD offset;
};
struct ResourceImage {
  IconImage image;
  WORD id;
};
#pragma pack(pop)

int wmain(int argc, wchar_t** argv) {
  if (argc != 4) return 1;
  const HMODULE launcher = LoadLibraryExW(argv[1], nullptr, LOAD_LIBRARY_AS_DATAFILE);
  const HMODULE app = LoadLibraryExW(argv[3], nullptr, LOAD_LIBRARY_AS_DATAFILE);
  if (!launcher || !app) return 1;
  const auto type = MAKEINTRESOURCEW(16);
  const auto name = MAKEINTRESOURCEW(1);
  std::vector<WORD> languages;
  EnumResourceLanguagesW(launcher, type, name,
      [](HMODULE, LPCWSTR, LPCWSTR, WORD language, LONG_PTR value) -> BOOL {
        reinterpret_cast<std::vector<WORD>*>(value)->push_back(language);
        return TRUE;
      }, reinterpret_cast<LONG_PTR>(&languages));
  FreeLibrary(launcher);
  const HRSRC version = FindResourceW(app, name, type);
  const DWORD version_size = version ? SizeofResource(app, version) : 0;
  const void* version_data = version ? LockResource(LoadResource(app, version)) : nullptr;
  if (!version_data || !version_size) return 1;
  std::ifstream input(std::filesystem::path(argv[2]), std::ios::binary);
  IconHeader header{};
  if (!input.read(reinterpret_cast<char*>(&header), sizeof(header)) ||
      header.reserved || header.type != 1 || !header.count) return 1;
  std::vector<FileImage> images(header.count);
  if (!input.read(reinterpret_cast<char*>(images.data()),
                  images.size() * sizeof(FileImage))) return 1;
  HANDLE update = BeginUpdateResourceW(argv[1], FALSE);
  if (!update) return 1;
  const WORD language = MAKELANGID(LANG_NEUTRAL, SUBLANG_NEUTRAL);
  std::vector<BYTE> group(sizeof(header) + images.size() * sizeof(ResourceImage));
  memcpy(group.data(), &header, sizeof(header));
  bool ok = true;
  for (size_t i = 0; ok && i < images.size(); ++i) {
    const auto& entry = images[i];
    ResourceImage resource{entry.image, static_cast<WORD>(1000 + i)};
    memcpy(group.data() + sizeof(header) + i * sizeof(resource), &resource, sizeof(resource));
    std::vector<BYTE> data(entry.image.size);
    input.seekg(entry.offset);
    ok = !!input.read(reinterpret_cast<char*>(data.data()), data.size()) &&
         UpdateResourceW(update, MAKEINTRESOURCEW(3), MAKEINTRESOURCEW(resource.id),
                         language, data.data(), entry.image.size);
  }
  // Group ID 1 sorts before any other icon group in the bootstrap executable.
  ok = ok && UpdateResourceW(update, MAKEINTRESOURCEW(14), MAKEINTRESOURCEW(1),
                             language, group.data(), static_cast<DWORD>(group.size()));
  const WORD version_language = MAKELANGID(LANG_ENGLISH, SUBLANG_ENGLISH_US);
  for (const WORD old_language : languages) {
    if (old_language != version_language) {
      ok = ok && UpdateResourceW(update, type, name, old_language, nullptr, 0);
    }
  }
  ok = ok && UpdateResourceW(update, type, name, version_language,
                             const_cast<void*>(version_data), version_size);
  const bool saved = EndUpdateResourceW(update, !ok) && ok;
  FreeLibrary(app);
  return saved ? 0 : 1;
}
