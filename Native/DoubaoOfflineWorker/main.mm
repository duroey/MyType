#import <Foundation/Foundation.h>
#include "flute_abi.h"
#include "worker_config.h"
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <sandbox.h>
#include <signal.h>
#include <unistd.h>
#include <array>
#include <cerrno>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <stdexcept>
#include <string>
#include <vector>

namespace fs = std::filesystem;

/** Write the complete protocol buffer, handling interrupted pipe writes.
 * Args:
 *   descriptor: Dedicated original stdout pipe, separate from native logs.
 *   bytes: Complete encoded NDJSON record.
 */
static void write_all(int descriptor, const std::string& bytes) {
    size_t offset = 0;
    while (offset < bytes.size()) {
        ssize_t written = write(descriptor, bytes.data() + offset, bytes.size() - offset);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) throw std::runtime_error("Protocol output pipe closed");
        offset += static_cast<size_t>(written);
    }
}

/** Encode a JSON event without allowing native stdout to corrupt the stream.
 * Args:
 *   descriptor: Dedicated protocol output descriptor.
 *   event: JSON-compatible event dictionary.
 */
static void emit(int descriptor, NSDictionary* event) {
    NSError* error = nil;
    NSData* data = [NSJSONSerialization dataWithJSONObject:event options:0 error:&error];
    if (!data) throw std::runtime_error("Could not serialize worker event");
    std::string line(static_cast<const char*>(data.bytes), data.length);
    line.push_back('\n');
    write_all(descriptor, line);
}

/** Read a complete frame component without treating truncation as clean EOF.
 * Args:
 *   destination: Output buffer with capacity for length bytes.
 *   length: Exact requested byte count.
 *   permit_eof: Whether EOF before the first byte is a valid stream close.
 * Returns:
 *   False for a permitted clean EOF; true after reading all bytes.
 */
static bool read_exact(void* destination, size_t length, bool permit_eof = false) {
    auto* output = static_cast<char*>(destination);
    size_t offset = 0;
    while (offset < length) {
        ssize_t count = read(STDIN_FILENO, output + offset, length - offset);
        if (count < 0 && errno == EINTR) continue;
        if (count == 0 && offset == 0 && permit_eof) return false;
        if (count <= 0) throw std::runtime_error("Truncated or unreadable input frame");
        offset += static_cast<size_t>(count);
    }
    return true;
}

/** Require a JSON object at a trust boundary.
 * Args:
 *   bytes: UTF-8 JSON bytes.
 *   purpose: Context included in a validation error.
 * Returns:
 *   Parsed dictionary retained for the current autorelease pool.
 */
static NSDictionary* parse_object(const std::vector<char>& bytes, const char* purpose) {
    NSData* data = [NSData dataWithBytes:bytes.data() length:bytes.size()];
    id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![object isKindOfClass:[NSDictionary class]])
        throw std::runtime_error(std::string(purpose) + " must be a JSON object");
    return static_cast<NSDictionary*>(object);
}

/** Resolve an installed file while rejecting absolute paths and escaping links.
 * Args:
 *   root: Canonical runtime directory.
 *   relative: Manifest path relative to that directory.
 * Returns:
 *   Canonical existing file inside the runtime directory.
 */
static fs::path runtime_file(const fs::path& root, NSString* relative) {
    if (![relative isKindOfClass:[NSString class]]) throw std::runtime_error("Missing runtime file path");
    fs::path child(relative.UTF8String);
    if (child.empty() || child.is_absolute()) throw std::runtime_error("Runtime paths must be relative");
    fs::path resolved = fs::canonical(root / child);
    fs::path local = resolved.lexically_relative(root);
    if (local.empty() || *local.begin() == ".." || !fs::is_regular_file(resolved))
        throw std::runtime_error("Runtime file escapes its installation directory");
    return resolved;
}

/** Verify the exact Mach-O identity before executing a private ABI image.
 * Args:
 *   path: Isolated bundle prepared from the supported client version.
 */
static void validate_image(const fs::path& path) {
    std::ifstream input(path, std::ios::binary);
    mach_header_64 header{};
    input.read(reinterpret_cast<char*>(&header), sizeof(header));
    if (!input || header.magic != MH_MAGIC_64 || header.cputype != CPU_TYPE_ARM64
        || header.filetype != MH_BUNDLE || header.sizeofcmds > worker_config::maximum_load_command_bytes)
        throw std::runtime_error("Runtime image is not the supported ARM64 bundle");
    std::vector<char> commands(header.sizeofcmds);
    input.read(commands.data(), commands.size());
    if (!input) throw std::runtime_error("Runtime load commands are truncated");
    size_t offset = 0;
    for (uint32_t i = 0; i < header.ncmds; ++i) {
        if (offset + sizeof(load_command) > commands.size()) break;
        load_command command{};
        std::memcpy(&command, commands.data() + offset, sizeof(command));
        if (command.cmdsize < sizeof(command) || offset + command.cmdsize > commands.size()) break;
        if (command.cmd == LC_UUID && command.cmdsize >= sizeof(uuid_command)) {
            uuid_command identity{};
            std::memcpy(&identity, commands.data() + offset, sizeof(identity));
            NSUUID* uuid = [[NSUUID alloc] initWithUUIDBytes:identity.uuid];
            if ([uuid.UUIDString isEqualToString:@(worker_config::image_uuid)]) return;
            throw std::runtime_error("Runtime image version does not match the recovered ABI");
        }
        offset += command.cmdsize;
    }
    throw std::runtime_error("Runtime image UUID is missing or malformed");
}

/** Record diagnostic process memory on stderr, outside the protocol channel.
 * Args:
 *   stage: Worker lifecycle checkpoint.
 */
static void memory_checkpoint(const char* stage) {
    task_vm_info_data_t info{};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&info), &count) == KERN_SUCCESS)
        fprintf(stderr, "MEMORY stage=%s resident_bytes=%llu peak_resident_bytes=%llu physical_footprint_bytes=%llu\n",
                stage, info.resident_size, info.resident_size_peak, info.phys_footprint);
}

/** Own one version-pinned native engine, reused across sequential sessions. */
class Engine {
    uintptr_t base_ = 0;
    RecoveredFluteHandle engine_ = nullptr;
    RecoveredFluteHandle filesystem_ = nullptr;
    RecoveredFluteHandle executor_ = nullptr;
    bool resource_loaded_ = false;
    bool active_ = false;
    bool received_audio_ = false;
    int output_;

    /** Resolve a verified ABI entry relative to the loaded image header. */
    template <typename Function> Function api(uintptr_t offset) const {
        return reinterpret_cast<Function>(base_ + offset);
    }

    /** Fail immediately on a nonzero native return value. */
    static void check(int status, const char* operation) {
        if (status != 0) throw std::runtime_error(std::string(operation) + " failed (" + std::to_string(status) + ")");
    }

    /** Copy native results before another inference call invalidates them.
     * Args:
     *   final: Whether the session has explicitly ended and its tail was flushed.
     */
    void results(bool final) {
        int32_t count = 0;
        check(api<RecoveredGetOutputNum>(RECOVERED_GetOutputNum_RVA)(executor_, &count), "GetOutputNum");
        if (count < 0 || count > worker_config::maximum_output_count) throw std::runtime_error("Invalid native output count");
        for (int32_t index = 0; index < count; ++index) {
            uint64_t rank = 0;
            check(api<RecoveredGetOutputShapeDim>(RECOVERED_GetOutputShapeDim_RVA)(executor_, index, &rank), "GetOutputShapeDim");
            if (rank == 0) continue;
            if (rank != 1) throw std::runtime_error("Unexpected native output rank");
            int64_t length = 0;
            check(api<RecoveredGetOutputShape>(RECOVERED_GetOutputShape_RVA)(executor_, index, &length), "GetOutputShape");
            if (length < 0 || static_cast<uint64_t>(length) > worker_config::maximum_result_bytes)
                throw std::runtime_error("Native output exceeds the protocol limit");
            if (!length) continue;
            std::vector<char> value(static_cast<size_t>(length));
            check(api<RecoveredGetOutput>(RECOVERED_GetOutput_RVA)(executor_, index, value.data(), value.size()), "GetOutput");
            NSDictionary* payload = parse_object(value, "Native result");
            // Other output slots contain timing/tracking statistics, not transcripts.
            if (![payload[@"results"] isKindOfClass:[NSArray class]]) continue;
            emit(output_, @{@"type": @"transcript", @"payload": payload, @"final": @(final)});
        }
    }

public:
    /** Bind the dedicated event descriptor without loading any native code. */
    explicit Engine(int output) : output_(output) {}

    /** Load the complete offline graph after validating its local manifest.
     * Args:
     *   directory: Installation containing runtime.json, bundle, model and dependencies.
     */
    void initialize(const fs::path& directory) {
        fs::path root = fs::canonical(directory);
        fs::path manifest_path = runtime_file(root, @"runtime.json");
        size_t size = fs::file_size(manifest_path);
        if (!size || size > worker_config::maximum_manifest_bytes) throw std::runtime_error("Invalid runtime manifest size");
        std::vector<char> bytes(size);
        std::ifstream manifest_input(manifest_path, std::ios::binary);
        manifest_input.read(bytes.data(), bytes.size());
        if (!manifest_input) throw std::runtime_error("Cannot read runtime manifest");
        NSDictionary* manifest = parse_object(bytes, "Runtime manifest");
        if (![manifest[@"schemaVersion"] isEqual:@1] || ![manifest[@"protocolVersion"] isEqual:@(worker_config::protocol_version)]
            || ![manifest[@"architecture"] isEqual:@"arm64"] || ![manifest[@"clientVersion"] isEqual:@"1.0.2"]
            || ![manifest[@"clientBuild"] isEqual:@"1000207"] || ![manifest[@"imageUUID"] isEqual:@(worker_config::image_uuid)]
            || ![manifest[@"executor"] isEqual:@(worker_config::executor_name)] || ![manifest[@"sampleRate"] isEqual:@16000]
            || ![manifest[@"channels"] isEqual:@1] || ![manifest[@"sampleFormat"] isEqual:@"s16le"])
            throw std::runtime_error("Runtime manifest is incompatible with this worker");
        fs::path bundle = runtime_file(root, manifest[@"engine"]);
        fs::path model = runtime_file(root, manifest[@"model"]);
        validate_image(bundle);
        char* error = nullptr;
        if (sandbox_init(worker_config::sandbox_profile, 0, &error) != 0) {
            std::string message = error ? error : "unknown sandbox error";
            sandbox_free_error(error);
            throw std::runtime_error("Cannot enforce offline execution: " + message);
        }
        if (!dlopen(bundle.c_str(), RTLD_NOW | RTLD_LOCAL)) {
            const char* reason = dlerror();
            throw std::runtime_error(std::string("Cannot load native engine: ") + (reason ? reason : "unknown"));
        }
        for (uint32_t i = 0; i < _dyld_image_count(); ++i) {
            std::error_code ignored;
            fs::path image = fs::canonical(_dyld_get_image_name(i), ignored);
            if (!ignored && image == bundle) base_ = reinterpret_cast<uintptr_t>(_dyld_get_image_header(i));
        }
        if (!base_) throw std::runtime_error("Loaded runtime image could not be located");
        check(api<RecoveredEngineCreate>(RECOVERED_EngineCreate_RVA)(&engine_), "EngineCreate");
        if (!engine_) throw std::runtime_error("EngineCreate returned a null engine");
        check(api<RecoveredEngineInitialize>(RECOVERED_EngineInitialize_RVA)(engine_), "EngineInitialize");
        void* guard = api<RecoveredBuiltinEncodeDataGuardCallbackGetter>(RECOVERED_BuiltinEncodeDataGuardCallbackGetter_RVA)();
        check(api<RecoveredRegisterEncodeDataGuardCallbackV2>(RECOVERED_RegisterEncodeDataGuardCallbackV2_RVA)(guard), "RegisterEncodeDataGuardCallbackV2");
        check(api<RecoveredFilesystemInit>(RECOVERED_FilesystemInit_RVA)(&filesystem_, model.c_str()), "FilesystemInit");
        RecoveredFluteHandle resource = nullptr;
        check(api<RecoveredResourceCreate>(RECOVERED_ResourceCreate_RVA)(&resource, filesystem_, "", "config.yaml"), "ResourceCreate");
        check(api<RecoveredEngineLoadResource>(RECOVERED_EngineLoadResource_RVA)(engine_, resource, ""), "EngineLoadResource");
        resource_loaded_ = true;
        check(api<RecoveredExecutorCreate>(RECOVERED_ExecutorCreate_RVA)(engine_, &executor_, "", worker_config::executor_name), "ExecutorCreate");
        if (!executor_) throw std::runtime_error("ExecutorCreate returned a null executor");
        memory_checkpoint("initialized");
        emit(output_, @{@"type": @"initialized", @"protocolVersion": @(worker_config::protocol_version)});
    }

    /** Begin one session using the original context management input.
     * Args:
     *   context: JSON object containing set_context; an empty frame uses empty context.
     */
    void begin(std::vector<char> context) {
        if (active_) throw std::runtime_error("Session already active");
        if (context.empty()) {
            const std::string empty = "{\"set_context\":{}}";
            context.assign(empty.begin(), empty.end());
        }
        NSDictionary* object = parse_object(context, "Context input");
        if (![object[@"set_context"] isKindOfClass:[NSDictionary class]]) throw std::runtime_error("Context input requires set_context object");
        check(api<RecoveredExecutorStart>(RECOVERED_ExecutorStart_RVA)(executor_), "ExecutorStart");
        active_ = true;
        received_audio_ = false;
        int64_t length = static_cast<int64_t>(context.size());
        check(api<RecoveredExecutorSetInput>(RECOVERED_ExecutorSetInput_RVA)(executor_, context.data(), &length, 1, -1, 2), "SetContext");
        check(api<RecoveredExecutorRun>(RECOVERED_ExecutorRun_RVA)(executor_), "RunContext");
        emit(output_, @{@"type": @"ready"});
    }

    /** Process one bounded PCM packet and emit the current replaceable segments. */
    void audio(const std::vector<char>& packet) {
        if (!active_ || packet.empty() || packet.size() % 2) throw std::runtime_error("Audio requires an active session and aligned PCM16 bytes");
        int64_t length = static_cast<int64_t>(packet.size());
        check(api<RecoveredExecutorSetInput>(RECOVERED_ExecutorSetInput_RVA)(executor_, packet.data(), &length, 1, 0, 2), "SetAudio");
        received_audio_ = true;
        check(api<RecoveredExecutorRun>(RECOVERED_ExecutorRun_RVA)(executor_), "RunAudio");
        results(false);
    }

    /** Flush both streaming and final-calibration branches before completion. */
    void end() {
        if (!active_) throw std::runtime_error("No active session to end");
        // The original graph aborts when a never-created audio tensor is flushed.
        // Start resets the executor for the following session without that flush.
        if (!received_audio_) {
            active_ = false;
            emit(output_, @{@"type": @"transcript", @"payload": @{@"results": @[]}, @"final": @YES});
            emit(output_, @{@"type": @"completed"});
            return;
        }
        check(api<RecoveredExecutorSetInputEnd>(RECOVERED_ExecutorSetInputEnd_RVA)(executor_), "EndInput");
        check(api<RecoveredExecutorRun>(RECOVERED_ExecutorRun_RVA)(executor_), "RunFinal");
        results(true);
        active_ = false;
        memory_checkpoint("session_completed");
        emit(output_, @{@"type": @"completed"});
    }

    /** Release engine-owned resources; the process owns all remaining app globals. */
    void release() {
        if (!base_) return;
        if (executor_) {
            check(api<RecoveredExecutorFree>(RECOVERED_ExecutorFree_RVA)(executor_), "ExecutorFree");
            executor_ = nullptr;
        }
        if (resource_loaded_) {
            check(api<RecoveredEngineUnloadResource>(RECOVERED_EngineUnloadResource_RVA)(engine_, ""), "EngineUnloadResource");
            resource_loaded_ = false;
        }
        if (filesystem_) {
            check(api<RecoveredFilesystemFree>(RECOVERED_FilesystemFree_RVA)(filesystem_), "FilesystemFree");
            filesystem_ = nullptr;
        }
        if (engine_) {
            check(api<RecoveredEngineFree>(RECOVERED_EngineFree_RVA)(engine_), "EngineFree");
            engine_ = nullptr;
        }
        memory_checkpoint("released");
    }
};

/** Run the local framed protocol without launching the input-method application.
 * Args:
 *   argc: Number of CLI arguments.
 *   argv: --runtime-directory followed by an installed runtime path.
 * Returns:
 *   Zero on normal EOF/shutdown; nonzero with a structured error on failure.
 */
int main(int argc, char** argv) {
    signal(SIGPIPE, SIG_IGN);
    int protocol = dup(STDOUT_FILENO);
    if (protocol < 0 || dup2(STDERR_FILENO, STDOUT_FILENO) < 0) return 2;
    setvbuf(stdout, nullptr, _IONBF, 0);
    setvbuf(stderr, nullptr, _IONBF, 0);
    Engine engine(protocol);
    int exit_status = 0;
    @autoreleasepool {
        try {
            if (argc != 3 || std::strcmp(argv[1], "--runtime-directory") != 0)
                throw std::runtime_error("Usage: MyTypeDoubaoWorker --runtime-directory PATH");
            engine.initialize(argv[2]);
            bool running = true;
            while (running) {
                @autoreleasepool {
                    std::array<unsigned char, 5> header{};
                    if (!read_exact(header.data(), header.size(), true)) break;
                    uint32_t size = static_cast<uint32_t>(header[1]) | (static_cast<uint32_t>(header[2]) << 8)
                        | (static_cast<uint32_t>(header[3]) << 16) | (static_cast<uint32_t>(header[4]) << 24);
                    if (size > worker_config::maximum_packet_bytes) throw std::runtime_error("Input frame exceeds the protocol limit");
                    std::vector<char> payload(size);
                    if (size) read_exact(payload.data(), size);
                    switch (header[0]) {
                        case 1: engine.begin(std::move(payload)); break;
                        case 2: engine.audio(payload); break;
                        case 3:
                            if (size) throw std::runtime_error("End frame must be empty");
                            engine.end(); break;
                        case 4: case 5:
                            if (size) throw std::runtime_error("Cancel/shutdown frame must be empty");
                            running = false; break;
                        default: throw std::runtime_error("Unknown input frame type");
                    }
                }
            }
        } catch (const std::exception& error) {
            exit_status = 1;
            try { emit(protocol, @{@"type": @"error", @"message": @(error.what())}); } catch (...) {}
        }
        try { engine.release(); }
        catch (const std::exception& error) {
            exit_status = 1;
            fprintf(stderr, "Native cleanup failed: %s\n", error.what());
        }
    }
    close(protocol);
    // Avoid unrelated input-method application destructors after explicit ASR cleanup.
    _exit(exit_status);
}
