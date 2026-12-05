#import "MSLProbe.h"
#import "ProbeLog.h"

#import <Metal/Metal.h>
#import <dispatch/dispatch.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstring>

namespace {

constexpr NSUInteger kWordCount = 64;
using Words = std::array<uint32_t, kWordCount>;

NSString *ComparisonSource(NSString *expectedLanguage) {
    return [NSString stringWithFormat:
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "#if !defined(__METAL_VERSION__) || __METAL_VERSION__ != %@\n"
         "#error The compiler selected an unexpected Metal shading language version.\n"
         "#endif\n"
         "kernel void amethystMSLCompare(device const uint *input [[buffer(0)]],\n"
         "                              device uint *output [[buffer(1)]],\n"
         "                              uint id [[thread_position_in_grid]]) {\n"
         "    output[id] = (input[id] ^ (id * 0x9E3779B9u)) + 0x10203040u;\n"
         "}\n", expectedLanguage];
}

id<MTLComputePipelineState> BuildPipeline(id<MTL4Compiler> compiler, id<MTLLibrary> library,
                                         NSString *entry, NSString *label) {
    if (!library) return nil;

    MTL4LibraryFunctionDescriptor *function = [MTL4LibraryFunctionDescriptor new];
    function.library = library;
    function.name = entry;
    MTL4ComputePipelineDescriptor *pipelineDescriptor = [MTL4ComputePipelineDescriptor new];
    pipelineDescriptor.computeFunctionDescriptor = function;
    NSError *error = nil;
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    id<MTLComputePipelineState> pipeline = [compiler newComputePipelineStateWithDescriptor:pipelineDescriptor
        compilerTaskOptions:nil error:&error];
    AmethystM0Log(@"[MSL] %@ pipeline %@ (%.2f ms) %@", label, pipeline ? @"PASS" : @"FAIL",
                  (CFAbsoluteTimeGetCurrent() - started) * 1000, error ?: @"");
    return pipeline;
}

id<MTLComputePipelineState> CompilePipeline(id<MTL4Compiler> compiler, MTLLanguageVersion language,
                                           NSString *source, NSString *entry, NSString *label) {
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.languageVersion = language;
    MTL4LibraryDescriptor *libraryDescriptor = [MTL4LibraryDescriptor new];
    libraryDescriptor.source = source;
    libraryDescriptor.options = options;
    libraryDescriptor.name = label;
    NSError *error = nil;
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    id<MTLLibrary> library = [compiler newLibraryWithDescriptor:libraryDescriptor error:&error];
    AmethystM0Log(@"[MSL] %@ library %@ (%.2f ms) %@", label, library ? @"PASS" : @"FAIL",
                  (CFAbsoluteTimeGetCurrent() - started) * 1000, error ?: @"");
    return BuildPipeline(compiler, library, entry, label);
}

enum class Result { Pass, Fail, Stopped, Timeout };

Result DispatchComparison(id<MTLDevice> device, id<MTL4CommandQueue> queue,
                          id<MTLComputePipelineState> pipeline, NSString *label, Words &readback) {
    if (!AmethystM0ShouldRun()) return Result::Stopped;

    Words input;
    for (uint32_t i = 0; i < input.size(); ++i) input[i] = 0xE00ABEF1u + i * 0x01121314u;
    constexpr NSUInteger byteCount = kWordCount * sizeof(uint32_t);
    id<MTLBuffer> inputBuffer = [device newBufferWithBytes:input.data() length:byteCount
        options:MTLResourceStorageModeShared];
    id<MTLBuffer> outputBuffer = [device newBufferWithLength:byteCount options:MTLResourceStorageModeShared];
    id<MTL4CommandAllocator> allocator = [device newCommandAllocator];
    id<MTL4CommandBuffer> commands = [device newCommandBuffer];

    NSError *error = nil;
    MTL4ArgumentTableDescriptor *tableDescriptor = [MTL4ArgumentTableDescriptor new];
    tableDescriptor.maxBufferBindCount = 2;
    id<MTL4ArgumentTable> arguments = [device newArgumentTableWithDescriptor:tableDescriptor error:&error];
    if (!inputBuffer || !outputBuffer || !allocator || !commands || !arguments) {
        AmethystM0Log(@"[MSL] %@ compute allocation FAIL %@", label, error ?: @"");
        return Result::Fail;
    }
    MTLResidencySetDescriptor *residencyDescriptor = [MTLResidencySetDescriptor new];
    residencyDescriptor.initialCapacity = 2;
    error = nil;
    id<MTLResidencySet> residency = [device newResidencySetWithDescriptor:residencyDescriptor error:&error];
    if (!residency) {
        AmethystM0Log(@"[MSL] %@ residency allocation FAIL %@", label, error ?: @"");
        return Result::Fail;
    }
    std::memset(outputBuffer.contents, 0xA5, byteCount);
    [residency addAllocation:inputBuffer];
    [residency addAllocation:outputBuffer];
    [residency commit];
    [arguments setAddress:inputBuffer.gpuAddress atIndex:0];
    [arguments setAddress:outputBuffer.gpuAddress atIndex:1];

    [commands beginCommandBufferWithAllocator:allocator];
    [commands useResidencySet:residency];
    id<MTL4ComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    if (!encoder) {
        [commands endCommandBuffer];
        AmethystM0Log(@"[MSL] %@ compute encoder FAIL", label);
        return Result::Fail;
    }
    [encoder setComputePipelineState:pipeline];
    [encoder setArgumentTable:arguments];
    const NSUInteger groupWidth = std::min(kWordCount, pipeline.threadExecutionWidth);
    [encoder dispatchThreads:MTLSizeMake(kWordCount, 1, 1)
        threadsPerThreadgroup:MTLSizeMake(groupWidth, 1, 1)];
    [encoder endEncoding];
    [commands endCommandBuffer];

    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    __block NSError *gpuError = nil;
    __block CFTimeInterval gpuSeconds = 0;
    NSArray *inFlight = @[queue, pipeline, commands, allocator, arguments, residency, inputBuffer, outputBuffer];
    MTL4CommitOptions *commitOptions = [MTL4CommitOptions new];
    [commitOptions addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
        (void)inFlight.count;
        gpuError = feedback.error;
        gpuSeconds = feedback.GPUEndTime - feedback.GPUStartTime;
        dispatch_semaphore_signal(finished);
    }];
    if (!AmethystM0ShouldRun()) return Result::Stopped;

    id<MTL4CommandBuffer> batch[] = {commands};
    AmethystM0Log(@"[MSL] %@ dispatching %lu words", label, (unsigned long)kWordCount);
    [queue commit:batch count:1 options:commitOptions];
    if (dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) != 0) {
        AmethystM0Log(@"[MSL] %@ GPU completion TIMEOUT", label);
        return Result::Timeout;
    }
    if (gpuError) {
        AmethystM0Log(@"[MSL] %@ GPU execution FAIL %@", label, gpuError);
        return Result::Fail;
    }

    std::memcpy(readback.data(), outputBuffer.contents, byteCount);
    for (uint32_t i = 0; i < readback.size(); ++i) {
        const uint32_t expected = (input[i] ^ (i * 0x9E3779B9u)) + 0x10203040u;
        if (readback[i] != expected) {
            AmethystM0Log(@"[MSL] %@ readback FAIL index=%u expected=0x%08x actual=0x%08x",
                          label, i, expected, readback[i]);
            return Result::Fail;
        }
    }
    AmethystM0Log(@"[MSL] %@ readback PASS %lu words first=0x%08x last=0x%08x GPU=%.3f ms",
                  label, (unsigned long)readback.size(), readback.front(), readback.back(), gpuSeconds * 1000);
    return Result::Pass;
}

} // namespace

int AmethystRunMSLProbe(void) {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device || ![device supportsFamily:MTLGPUFamilyMetal4]) {
        AmethystM0Log(@"[MSL] Metal 4 device unavailable");
        return 1;
    }
    AmethystM0Log(@"[MSL] Metal device %@ Apple9=%@", device.name,
                  [device supportsFamily:MTLGPUFamilyApple9] ? @"yes" : @"no");

    NSError *error = nil;
    id<MTL4Compiler> compiler = [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
    id<MTL4CommandQueue> queue = [device newMTL4CommandQueue];
    if (!compiler || !queue) {
        AmethystM0Log(@"[MSL] Metal 4 compiler or command queue unavailable %@", error ?: @"");
        return 1;
    }

    int failures = 0;
    const MTLLanguageVersion versions[] = {MTLLanguageVersion4_0, MTLLanguageVersion4_1};
    NSString *const labels[] = {@"MSL 4.0", @"MSL 4.1"};
    NSString *const languageMacros[] = {@"400", @"410"};
    Words outputs[2] = {};
    bool passed[2] = {};
    for (NSUInteger i = 0; i < 2; ++i) {
        if (!AmethystM0ShouldRun()) return failures + 1;
        id<MTLComputePipelineState> pipeline = CompilePipeline(compiler, versions[i],
            ComparisonSource(languageMacros[i]), @"amethystMSLCompare", labels[i]);
        Result result = pipeline ? DispatchComparison(device, queue, pipeline, labels[i], outputs[i]) : Result::Fail;
        if (result == Result::Timeout) return -1;
        if (result == Result::Stopped) return failures + 1;
        passed[i] = result == Result::Pass;
        failures += !passed[i];
    }

    if (passed[0] && passed[1]) {
        const bool equal = outputs[0] == outputs[1];
        AmethystM0Log(@"[MSL] Reference and candidate output equality %@", equal ? @"PASS" : @"FAIL");
        failures += !equal;
    }

    if (!AmethystM0ShouldRun()) return failures + 1;
    NSURL *shadowURL = [NSBundle.mainBundle URLForResource:@"lighting" withExtension:@"metal"];
    error = nil;
    NSString *shadow = shadowURL ? [NSString stringWithContentsOfURL:shadowURL
        encoding:NSUTF8StringEncoding error:&error] : nil;
    if (!shadow.length) {
        AmethystM0Log(@"[MSL] sun-shadow source FAIL %@", error ?: @"lighting.metal missing");
        return failures + 1;
    }
    if (!CompilePipeline(compiler, MTLLanguageVersion4_1, shadow, @"amethystSunShadow", @"sun-shadow MSL 4.1")) {
        ++failures;
    }

    if (!AmethystM0ShouldRun()) return failures + 1;
    NSURL *libraryURL = [NSBundle.mainBundle URLForResource:@"lighting" withExtension:@"metallib"];
    error = nil;
    id<MTLLibrary> library = libraryURL ? [device newLibraryWithURL:libraryURL error:&error] : nil;
    AmethystM0Log(@"[MSL] packaged sun-shadow MSL 4.1 library %@ %@",
                  library ? @"PASS" : @"FAIL", error.localizedDescription ?: (libraryURL ? @"" : @"lighting.metallib missing"));
    if (!BuildPipeline(compiler, library, @"amethystSunShadow", @"packaged sun-shadow MSL 4.1")) {
        ++failures;
    }
    return failures;
}
