#pragma once
#include <cstddef>

// Bounded defaults for the local worker protocol, not model hyperparameters.
namespace worker_config {
constexpr size_t maximum_packet_bytes = 1024 * 1024;
constexpr size_t maximum_result_bytes = 1024 * 1024;
constexpr size_t maximum_manifest_bytes = 64 * 1024;
constexpr size_t maximum_load_command_bytes = 1024 * 1024;
constexpr int maximum_output_count = 8;
constexpr int protocol_version = 1;
constexpr const char* image_uuid = "8F8CE856-27EB-3934-8635-6183EAAF14B6";
constexpr const char* executor_name = "universal_asr_executor";
constexpr const char* sandbox_profile =
    "(version 1)(allow default)(deny network*)(deny file-write*)"
    "(allow file-write* (literal \"/dev/null\"))";
}
