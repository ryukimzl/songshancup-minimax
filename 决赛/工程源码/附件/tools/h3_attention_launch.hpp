#pragma once

#include "h3_attention_image.hpp"

#include <infinicore/context/context.hpp>
#include <infinicore/ops/mha.hpp>
#include <infinicore/tensor.hpp>

#include <array>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <limits>
#include <optional>
#include <stdexcept>
#include <string>

namespace h3_candidate {

using infinicore::Device;
using infinicore::Tensor;
inline const infinicore::Shape verified_shape{1, 27570, 7, 128};

inline void check_hip(int status, const char *operation) {
    if (status != 0) {
        throw std::runtime_error(std::string(operation) + " failed with HIP status " + std::to_string(status));
    }
}

class Library {
public:
    Library() {
        const char *path = std::getenv("FL2VA_H3_HIP_LIBRARY");
        if (path == nullptr) {
            throw std::runtime_error("Missing verified HIP runtime path");
        }
        handle_ = dlopen(path, RTLD_NOW | RTLD_LOCAL | RTLD_NOLOAD);
        if (handle_ == nullptr) {
            throw std::runtime_error("Cannot locate the loaded HIP runtime: " + std::string(path));
        }
    }

    ~Library() { dlclose(handle_); }
    Library(const Library &) = delete;
    Library &operator=(const Library &) = delete;

    template <typename Signature>
    Signature symbol(const char *name) const {
        void *address = dlsym(handle_, name);
        if (address == nullptr) {
            throw std::runtime_error("Missing HIP runtime symbol: " + std::string(name));
        }
        return reinterpret_cast<Signature>(address);
    }

private:
    void *handle_ = nullptr;
};

class Kernel {
public:
    explicit Kernel(Device device) : device_(device), stream_(infinicore::context::getStream()) {
        const auto load = library_.symbol<int (*)(void **, const void *)>("hipModuleLoadData");
        const auto get = library_.symbol<int (*)(void **, void *, const char *)>("hipModuleGetFunction");
        launch_ = library_.symbol<Launch>("hipModuleLaunchKernel");
        unload_ = library_.symbol<int (*)(void *)>("hipModuleUnload");
        check_hip(load(&module_, h3_candidate_image::code), "hipModuleLoadData");
        try {
            check_hip(get(&function_, module_, h3_candidate_image::symbol), "hipModuleGetFunction");
        } catch (...) {
            unload_(module_);
            throw;
        }
    }

    ~Kernel() { unload_(module_); }
    Kernel(const Kernel &) = delete;
    Kernel &operator=(const Kernel &) = delete;

    Tensor run(const std::array<Tensor, 3> &inputs, float scale) {
        if (infinicore::context::getDevice() != device_ || infinicore::context::getStream() != stream_) {
            throw std::runtime_error("H3 attention worker device or stream changed");
        }
        if (disabled_) {
            return infinicore::op::mha(inputs[0], inputs[1], inputs[2], std::nullopt, scale, false);
        }
        std::array<Tensor, 3> packed;
        for (std::size_t i = 0; i < inputs.size(); ++i) {
            const auto &input = inputs[i];
            if (input->is_contiguous() && aligned(input)) {
                packed[i] = input;
                continue;
            }
            if (!buffers_[i]) {
                buffers_[i] = Tensor::empty(verified_shape, input->dtype(), device_);
            }
            buffers_[i]->copy_from(input);
            packed[i] = buffers_[i];
        }
        auto output = Tensor::empty(verified_shape, inputs.front()->dtype(), device_);
        if (!aligned(packed[0]) || !aligned(packed[1]) || !aligned(packed[2]) || !aligned(output)) {
            throw std::runtime_error("H3 attention received unaligned storage");
        }

        h3_candidate_image::Arguments args{packed[0]->data(), packed[1]->data(), packed[2]->data(), output->data()};
        check_hip(launch_(function_, h3_candidate_image::grid_x, 1, 1,
                          h3_candidate_image::block_x, 1, 1,
                          h3_candidate_image::shared_bytes, stream_, args.values, nullptr),
                  "hipModuleLaunchKernel");
        if (calls_ == 0) {
            auto reference = infinicore::op::mha(inputs[0], inputs[1], inputs[2], std::nullopt, scale, false);
            if (!verify_real_input(output, reference)) {
                disabled_ = true;
                return reference;
            }
        }
        if (++calls_ == 2) {
            std::fprintf(stderr, "H3_MHA_CANDIDATE_ACTIVE {\"device\":%zu,\"code_sha256\":\"%s\"}\n",
                         device_.getIndex(), h3_candidate_image::sha256);
            std::fflush(stderr);
        }
        return output;
    }

private:
    using Launch = int (*)(void *, unsigned, unsigned, unsigned, unsigned, unsigned,
                           unsigned, unsigned, void *, void **, void **);

    static bool aligned(const Tensor &tensor) {
        return reinterpret_cast<std::uintptr_t>(tensor->data()) % 16 == 0;
    }

    static float as_float(std::uint16_t value) {
        const std::uint32_t bits = static_cast<std::uint32_t>(value) << 16;
        float result;
        std::memcpy(&result, &bits, sizeof(result));
        return result;
    }

    bool verify_real_input(const Tensor &candidate, const Tensor &reference) const {
        infinicore::context::syncStream();
        auto candidate_cpu = candidate->to(Device::cpu());
        auto reference_cpu = reference->contiguous()->to(Device::cpu());
        infinicore::context::syncStream();
        auto *actual = reinterpret_cast<const std::uint16_t *>(candidate_cpu->data());
        auto *expected = reinterpret_cast<const std::uint16_t *>(reference_cpu->data());
        double squared_error = 0, squared_reference = 0;
        std::size_t outside = 0;
        float max_abs = 0;
        bool finite = true;
        for (std::size_t i = 0; i < candidate_cpu->numel(); ++i) {
            const float x = as_float(actual[i]);
            const float y = as_float(expected[i]);
            const float error = std::abs(x - y);
            finite = finite && std::isfinite(x) && std::isfinite(y) && std::isfinite(error);
            if (error > 0.005 + 0.02 * std::abs(y)) {
                ++outside;
            }
            if (error > max_abs) {
                max_abs = error;
            }
            squared_error += static_cast<double>(error) * error;
            squared_reference += static_cast<double>(y) * y;
        }
        const double relative_rmse = squared_reference > 0
            ? std::sqrt(squared_error / squared_reference)
            : (squared_error == 0 ? 0 : std::numeric_limits<double>::infinity());
        const bool passed = finite && outside == 0 && relative_rmse <= 0.01;
        std::fprintf(stderr,
                     "H3_MHA_REAL_CHECK {\"device\":%zu,\"status\":\"%s\",\"outside_tolerance\":%zu,"
                     "\"relative_rmse\":%.9g,\"max_abs_error\":%.9g,\"code_sha256\":\"%s\"}\n",
                     device_.getIndex(), passed ? "PASS" : "FAIL", outside,
                     std::isfinite(relative_rmse) ? relative_rmse : -1.0,
                     std::isfinite(max_abs) ? max_abs : -1.0, h3_candidate_image::sha256);
        std::fflush(stderr);
        return passed;
    }

    const Device device_;
    void *const stream_;
    Library library_;
    void *module_ = nullptr;
    void *function_ = nullptr;
    Launch launch_ = nullptr;
    int (*unload_)(void *) = nullptr;
    std::array<Tensor, 3> buffers_;
    std::size_t calls_ = 0;
    bool disabled_ = false;
};

inline Tensor attention(const Tensor &q, const Tensor &k, const Tensor &v, float scale) {
    if (q->device().getType() != Device::Type::HYGON ||
        q->device() != k->device() || q->device() != v->device() ||
        q->dtype() != infinicore::DataType::BF16 || q->dtype() != k->dtype() || q->dtype() != v->dtype() ||
        q->shape() != verified_shape || k->shape() != verified_shape || v->shape() != verified_shape ||
        !(std::abs(scale - 0.08838834764831845f) < 1e-7f) || infinicore::context::isGraphRecording()) {
        return infinicore::op::mha(q, k, v, std::nullopt, scale, false);
    }
    static thread_local bool launch_failed = false;
    if (!launch_failed) {
        try {
            static thread_local Kernel kernel(q->device());
            return kernel.run({q, k, v}, scale);
        } catch (const std::exception &error) {
            launch_failed = true;
            std::fprintf(stderr, "H3_MHA_CANDIDATE_ERROR device=%zu reason=%s\n",
                         q->device().getIndex(), error.what());
            std::fflush(stderr);
        }
    }
    return infinicore::op::mha(q, k, v, std::nullopt, scale, false);
}
} // namespace h3_candidate
