#include <AudioToolbox/AudioToolbox.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>

// CPAL on iOS plays to a separate RemoteIO unit. Keep it running across
// both AVAudioSession transitions and count only frames requested by Core Audio.
static _Atomic uint64_t rendered;
static _Atomic bool muted;
static float tone[40]; // One period of 1,200 Hz at 48 kHz.

void mute_playback_tone(void) {
    atomic_store_explicit(&muted, true, memory_order_relaxed);
}

uint64_t playback_frames(void) {
    return atomic_load_explicit(&rendered, memory_order_relaxed);
}

static OSStatus render(void *context, AudioUnitRenderActionFlags *flags,
                       const AudioTimeStamp *time, UInt32 bus, UInt32 frames,
                       AudioBufferList *output) {
    if (!output || output->mNumberBuffers != 1 || !output->mBuffers[0].mData ||
        output->mBuffers[0].mDataByteSize < frames * 2 * sizeof(float))
        return kAudio_ParamError;
    float *samples = output->mBuffers[0].mData;
    uint64_t start = playback_frames();
    bool silent = atomic_load_explicit(&muted, memory_order_relaxed);
    for (UInt32 i = 0; i < frames; ++i)
        samples[2 * i] = samples[2 * i + 1] = silent ? 0 : tone[(start + i) % 40];
    atomic_store_explicit(&rendered, start + frames, memory_order_relaxed);
    return noErr;
}

OSStatus start_playback(void) {
    for (int i = 0; i < 40; ++i)
        tone[i] = 0.1f * sinf(2 * M_PI * i / 40);
    AudioComponentDescription desc = {kAudioUnitType_Output, kAudioUnitSubType_RemoteIO,
                                      kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent component = AudioComponentFindNext(NULL, &desc);
    if (!component) return kAudio_ParamError;
    AudioUnit unit;
    OSStatus status = AudioComponentInstanceNew(component, &unit);
    if (status) return status;
    AudioStreamBasicDescription stereo = {
        48000, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked, 8, 1, 8, 2, 32, 0
    };
    status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input,
                                  0, &stereo, sizeof(stereo));
    if (status) return status;
    AURenderCallbackStruct callback = {render, NULL};
    status = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input,
                                  0, &callback, sizeof(callback));
    if (status) return status;
    status = AudioUnitInitialize(unit);
    return status ? status : AudioOutputUnitStart(unit);
}
