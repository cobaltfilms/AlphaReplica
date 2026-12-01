// braw-replica — Blackmagic RAW plugin for AlphaReplica.
// MIT licence (see LICENSE in this folder). Built against Blackmagic Design's free
// Blackmagic RAW SDK, which is NOT part of this repository and keeps its own licence.
//
//   braw-replica probe <file.braw>                              → JSON on stdout
//   braw-replica still <file.braw> --seconds S --max N --out F  → JPEG at F
//
// Written after the SDK's ProcessClip sample (SDK 4.x/5.x). Build with ./build.sh.

#include "BlackmagicRawAPI.h"
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#include <atomic>
#include <cstdio>
#include <string>

static NSString *LibrariesPath() {
    NSString *env = NSProcessInfo.processInfo.environment[@"BRAW_LIBRARIES"];
    if (env.length) return env;
    // Next to this executable (build.sh copies the framework there), then the SDK's default place.
    NSString *here = [[NSBundle.mainBundle.executablePath stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"Libraries"];
    if ([NSFileManager.defaultManager fileExistsAtPath:here]) return here;
    return @"/Applications/Blackmagic RAW/Blackmagic RAW SDK/Mac/Libraries";
}

static NSString *ToNS(CFStringRef s) { return s ? (__bridge NSString *)s : @""; }

static id VariantToObject(const Variant &v) {
    switch (v.vt) {
        case blackmagicRawVariantTypeS16: return @(v.iVal);
        case blackmagicRawVariantTypeU16: return @(v.uiVal);
        case blackmagicRawVariantTypeS32: return @(v.intVal);
        case blackmagicRawVariantTypeU32: return @(v.uintVal);
        case blackmagicRawVariantTypeFloat32: return @(v.fltVal);
        case blackmagicRawVariantTypeString: return ToNS(v.bstrVal);
        default: return nil;
    }
}

// MARK: - Decode one frame

class Callback : public IBlackmagicRawCallback {
public:
    explicit Callback(uint32_t maxEdge) : m_maxEdge(maxEdge) {}
    virtual ~Callback() {}
    CGImageRef image = nullptr;
    std::atomic<bool> failed{false};

    void ReadComplete(IBlackmagicRawJob *readJob, HRESULT result, IBlackmagicRawFrame *frame) override {
        IBlackmagicRawJob *decodeJob = nullptr;
        if (result == S_OK) result = frame->SetResourceFormat(blackmagicRawResourceFormatRGBAU8);
        // Quarter resolution is plenty for a still and much faster.
        if (result == S_OK) frame->SetResolutionScale(blackmagicRawResolutionScaleQuarter);
        if (result == S_OK) result = frame->CreateJobDecodeAndProcessFrame(nullptr, nullptr, &decodeJob);
        if (result == S_OK) result = decodeJob->Submit();
        if (result != S_OK) { failed = true; if (decodeJob) decodeJob->Release(); }
        readJob->Release();
    }

    void ProcessComplete(IBlackmagicRawJob *job, HRESULT result, IBlackmagicRawProcessedImage *img) override {
        uint32_t w = 0, h = 0; void *res = nullptr;
        if (result == S_OK) result = img->GetWidth(&w);
        if (result == S_OK) result = img->GetHeight(&h);
        if (result == S_OK) result = img->GetResource(&res);
        if (result == S_OK && res) {
            CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceITUR_709);
            CGContextRef ctx = CGBitmapContextCreate(res, w, h, 8, w * 4, cs, kCGImageAlphaNoneSkipLast | kCGBitmapByteOrderDefault);
            image = ctx ? CGBitmapContextCreateImage(ctx) : nullptr;
            if (ctx) CGContextRelease(ctx);
            CGColorSpaceRelease(cs);
        }
        if (!image) failed = true;
        job->Release();
    }

    void DecodeComplete(IBlackmagicRawJob *, HRESULT) override {}
    void TrimProgress(IBlackmagicRawJob *, float) override {}
    void TrimComplete(IBlackmagicRawJob *, HRESULT) override {}
    void SidecarMetadataParseWarning(IBlackmagicRawClip *, CFStringRef, uint32_t, CFStringRef) override {}
    void SidecarMetadataParseError(IBlackmagicRawClip *, CFStringRef, uint32_t, CFStringRef) override {}
    void PreparePipelineComplete(void *, HRESULT) override {}
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID, LPVOID *) override { return E_NOTIMPL; }
    ULONG STDMETHODCALLTYPE AddRef() override { return 0; }
    ULONG STDMETHODCALLTYPE Release() override { return 0; }
private:
    uint32_t m_maxEdge;
};

static bool WriteJPEG(CGImageRef img, NSString *path, uint32_t maxEdge) {
    size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
    double k = MIN(1.0, (double)maxEdge / (double)MAX(w, h));
    size_t tw = MAX((size_t)1, (size_t)(w * k)), th = MAX((size_t)1, (size_t)(h * k));
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(nullptr, tw, th, 8, 0, cs, kCGImageAlphaNoneSkipLast);
    CGColorSpaceRelease(cs);
    if (!ctx) return false;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, tw, th), img);
    CGImageRef small = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], CFSTR("public.jpeg"), 1, nullptr);
    if (!dest) { CGImageRelease(small); return false; }
    NSDictionary *opts = @{(__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @0.8};
    CGImageDestinationAddImage(dest, small, (__bridge CFDictionaryRef)opts);
    bool ok = CGImageDestinationFinalize(dest);
    CFRelease(dest); CGImageRelease(small);
    return ok;
}

// MARK: - main

static int Fail(const char *why) { fprintf(stderr, "braw-replica: %s\n", why); return 1; }

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 3) return Fail("usage: braw-replica probe <file> | still <file> --seconds S --max N --out F");
        std::string mode = argv[1];
        NSString *file = @(argv[2]);
        double seconds = 0; uint32_t maxEdge = 480; NSString *out = nil;
        for (int i = 3; i + 1 < argc; i += 2) {
            std::string k = argv[i];
            if (k == "--seconds") seconds = atof(argv[i + 1]);
            else if (k == "--max") maxEdge = (uint32_t)atoi(argv[i + 1]);
            else if (k == "--out") out = @(argv[i + 1]);
        }

        IBlackmagicRawFactory *factory = CreateBlackmagicRawFactoryInstanceFromPath((__bridge CFStringRef)LibrariesPath());
        if (!factory) return Fail("cannot load BlackmagicRawAPI.framework (set BRAW_LIBRARIES)");
        IBlackmagicRaw *codec = nullptr;
        if (factory->CreateCodec(&codec) != S_OK) return Fail("cannot create the codec");
        IBlackmagicRawClip *clip = nullptr;
        if (codec->OpenClip((__bridge CFStringRef)file, &clip) != S_OK) return Fail("cannot open the clip");

        uint32_t w = 0, h = 0; float fps = 0; uint64_t frames = 0;
        clip->GetWidth(&w); clip->GetHeight(&h); clip->GetFrameRate(&fps); clip->GetFrameCount(&frames);

        if (mode == "probe") {
            NSMutableDictionary *j = [@{@"codec": @"Blackmagic RAW", @"width": @(w), @"height": @(h), @"fps": @(fps), @"frames": @(frames)} mutableCopy];
            CFStringRef tc = nullptr;
            if (clip->GetTimecodeForFrame(0, &tc) == S_OK && tc) j[@"timecode"] = ToNS(tc);
            NSMutableDictionary *cam = [NSMutableDictionary dictionary];
            CFStringRef camType = nullptr;
            if (clip->GetCameraType(&camType) == S_OK && camType) cam[@"camera"] = ToNS(camType);
            IBlackmagicRawMetadataIterator *it = nullptr;
            if (clip->GetMetadataIterator(&it) == S_OK && it) {
                NSDictionary *wanted = @{@"iso": @"iso", @"white_balance_kelvin": @"wb", @"white_balance_tint": @"tint",
                                         @"lens_type": @"lens", @"focal_length": @"focal", @"shutter_value": @"shutter",
                                         @"sensor_rate": @"sensorFps", @"compression_ratio": @"compression"};
                CFStringRef key = nullptr; Variant v;
                while (true) {
                    if (it->GetKey(&key) != S_OK) break;
                    VariantInit(&v);
                    if (it->GetData(&v) == S_OK) {
                        NSString *k = wanted[ToNS(key)];
                        id val = VariantToObject(v);
                        if (k && val) cam[k] = [NSString stringWithFormat:@"%@", val];
                    }
                    VariantClear(&v);
                    if (it->Next() != S_OK) break;
                }
                it->Release();
            }
            if (cam[@"compression"]) j[@"codec"] = [NSString stringWithFormat:@"Blackmagic RAW %@", cam[@"compression"]];
            [cam removeObjectForKey:@"compression"];
            j[@"camera"] = cam;
            NSData *json = [NSJSONSerialization dataWithJSONObject:j options:0 error:nil];
            fwrite(json.bytes, 1, json.length, stdout);
            fputc('\n', stdout);
        } else if (mode == "still") {
            if (!out) return Fail("still needs --out");
            uint64_t frame = (uint64_t)MAX(0.0, seconds * fps);
            if (frames > 0 && frame >= frames) frame = frames - 1;
            Callback cb(maxEdge);
            codec->SetCallback(&cb);
            IBlackmagicRawJob *readJob = nullptr;
            if (clip->CreateJobReadFrame(frame, &readJob) != S_OK || readJob->Submit() != S_OK) return Fail("cannot read the frame");
            codec->FlushJobs();
            if (cb.failed || !cb.image) return Fail("decoding failed");
            bool ok = WriteJPEG(cb.image, out, maxEdge);
            CGImageRelease(cb.image);
            if (!ok) return Fail("cannot write the JPEG");
        } else {
            return Fail("unknown mode");
        }
        clip->Release(); codec->Release(); factory->Release();
    }
    return 0;
}
