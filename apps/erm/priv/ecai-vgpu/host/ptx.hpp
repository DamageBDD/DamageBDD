// SPDX-License-Identifier: Apache-2.0
#pragma once
#include <cstdint>
#include <cstddef>
#include <string>
#include <vector>
#include <memory>
namespace ptx {
struct Buffer {uint64_t base; size_t size; uint8_t* data;};
struct Shape {uint32_t grid[3], block[3], shared;};
class Engine {
    struct Impl;
    std::unique_ptr<Impl> impl;
public:
    Engine();
    ~Engine();
    int load(uint32_t module,const std::string &text);
    int unload(uint32_t module);
    int lookup(uint32_t module,const std::string &entry,std::vector<uint32_t> &sizes);
    int launch(uint32_t module,const std::string &entry,const Shape &shape,const std::vector<uint64_t>&args,const std::vector<Buffer>&buffers);
};
}
