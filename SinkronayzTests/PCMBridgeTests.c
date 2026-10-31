#include "../Sinkronayz/Audio/Realtime/PCMBridge.h"
#include <assert.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <sched.h>
#include <stdio.h>
#include <string.h>

static AudioStreamBasicDescription format(double rate, uint32_t channels, bool planar) {
    AudioStreamBasicDescription f = {0};
    f.mSampleRate = rate; f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked |
        (planar ? kAudioFormatFlagIsNonInterleaved : 0);
    f.mBitsPerChannel = 32; f.mChannelsPerFrame = channels; f.mFramesPerPacket = 1;
    f.mBytesPerPacket = f.mBytesPerFrame = (planar ? 1 : channels) * 4;
    return f;
}
static PCMChannel channel(double rate, uint32_t c) { return (PCMChannel){0, c, format(rate, 2, false)}; }
static PCMBridge *bridge(double firstRate, double secondRate, uint32_t capacity) {
    return PCMBridgeCreate(channel(48000, 0), channel(48000, 1),
        channel(firstRate, 0), channel(firstRate, 1), false,
        channel(secondRate, 0), channel(secondRate, 1), false, capacity, 4800, 512);
}
static PCMBridge *sourceBridge(double sourceRate, double firstRate, double secondRate, uint32_t capacity) {
    return PCMBridgeCreate(channel(sourceRate, 0), channel(sourceRate, 1),
        channel(firstRate, 0), channel(firstRate, 1), false,
        channel(secondRate, 0), channel(secondRate, 1), false,
        capacity, (uint32_t)(sourceRate / 10), 512);
}
static void capture(PCMBridge *b, AudioBufferList *in) {
    AudioTimeStamp ts = {0}; AudioBufferList out = {0};
    assert(PCMBridgeCaptureIOProc(0, &ts, in, &ts, &out, &ts, b) == noErr);
}
static void render(PCMBridge *b, unsigned index, AudioBufferList *out) {
    AudioTimeStamp ts = {0}; AudioBufferList in = {0};
    assert(PCMBridgeOutputIOProc(0, &ts, &in, &ts, out, &ts, PCMBridgeOutputContext(b, index)) == noErr);
}
typedef struct {
    PCMIOProcContext *context;
    AudioBufferList *output;
    _Atomic bool started, finished;
} GatedRenderThread;
static void *gatedRenderThread(void *raw) {
    GatedRenderThread *thread = raw;
    AudioTimeStamp ts = {0}; AudioBufferList in = {0};
    atomic_store(&thread->started, true);
    for (unsigned i=0;i<8;++i)
        assert(PCMBridgeGatedOutputIOProc(0,&ts,&in,&ts,thread->output,&ts,thread->context)==noErr);
    atomic_store(&thread->finished, true);
    return NULL;
}
static void gatedCallbackLifetime(void) {
    // A real production callback remains counted until it leaves. Detachment must
    // refuse to release the bridge while an output callback is inside the sinc path.
    PCMBridge *b=PCMBridgeCreate(channel(48000,0),channel(48000,1),channel(48000,0),channel(48000,1),false,
        channel(48000,0),channel(48000,1),false,1048576,4800,65536); assert(b);
    float inputSamples[1024];
    for(unsigned i=0;i<512;++i) { inputSamples[2*i]=0.25f; inputSamples[2*i+1]=-0.5f; }
    AudioBufferList input={1,{{2,sizeof(inputSamples),inputSamples}}};
    PCMIOProcContext *captureContext=PCMIOProcContextCreateCapture(b); assert(captureContext);
    AudioTimeStamp ts={0}; AudioBufferList empty={0};
    for(unsigned i=0;i<150;++i)
        assert(PCMBridgeGatedCaptureIOProc(0,&ts,&input,&ts,&empty,&ts,captureContext)==noErr);
    PCMIOProcContext *outputContext=PCMIOProcContextCreateOutput(b,0); assert(outputContext);
    float rendered[65536*2]={0}; AudioBufferList output={1,{{2,sizeof(rendered),rendered}}};
    GatedRenderThread context={.context=outputContext,.output=&output};
    atomic_init(&context.started,false); atomic_init(&context.finished,false);
    pthread_t worker; assert(!pthread_create(&worker,NULL,gatedRenderThread,&context));
    while(!atomic_load(&context.started)) sched_yield();
    bool observed=false;
    while(!atomic_load(&context.finished)) {
        if(PCMIOProcContextInFlight(outputContext)>0) {
            observed=true;
            PCMIOProcContextDisable(outputContext);
            assert(!PCMIOProcContextDetachBridge(outputContext));
            break;
        }
        sched_yield();
    }
    assert(observed);
    assert(!pthread_join(worker,NULL));
    assert(PCMIOProcContextInFlight(outputContext)==0);
    assert(PCMIOProcContextDetachBridge(outputContext));
    assert(PCMIOProcContextDetachBridge(captureContext));
    PCMBridgeDestroy(b);
    PCMIOProcContextDestroy(outputContext);
    PCMIOProcContextDestroy(captureContext);

    // A lost device can invoke client data late. Its tombstone remains allocated,
    // disabled and detached, so it silences output without touching freed PCM.
    b=bridge(48000,48000,96000); assert(b);
    PCMIOProcContext *tombstone=PCMIOProcContextCreateOutput(b,1); assert(tombstone);
    PCMIOProcContextDisable(tombstone);
    assert(PCMIOProcContextDetachBridge(tombstone));
    PCMBridgeDestroy(b);
    memset(rendered,0x7f,sizeof(rendered));
    assert(PCMBridgeGatedOutputIOProc(0,&ts,&empty,&ts,&output,&ts,tombstone)==noErr);
    for(size_t i=0;i<sizeof(rendered)/sizeof(rendered[0]);++i) assert(rendered[i]==0);
    PCMIOProcContextRetainTombstone(tombstone);
}
static void fill(PCMBridge *b, unsigned blocks, float l, float r) {
    float samples[1024];
    for (unsigned j = 0; j < 512; ++j) { samples[j*2] = l; samples[j*2+1] = r; }
    AudioBufferList in = {1, {{2, sizeof(samples), samples}}};
    for (unsigned j = 0; j < blocks; ++j) capture(b, &in);
}
static void mappingAndSafety(void) {
    // A disabled physical input slot before a planar tap; two differently mapped outputs.
    PCMChannel li = {1, 0, format(48000, 2, true)}, ri = {2, 1, format(48000, 2, true)};
    PCMChannel fl = {0, 2, format(44100, 4, false)}, fr = {0, 0, format(44100, 4, false)};
    AudioStreamBasicDescription intFormat = format(48000, 2, true);
    intFormat.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
    intFormat.mBitsPerChannel = 16; intFormat.mBytesPerPacket = intFormat.mBytesPerFrame = 2;
    PCMChannel sl = {0, 0, intFormat}, sr = {1, 1, intFormat};
    PCMBridge *b = PCMBridgeCreate(li, ri, fl, fr, false, sl, sr, false, 96000, 4800, 512); assert(b);
    float l[512], r[512];
    for (unsigned j=0;j<512;++j) { l[j]=0.25f; r[j]=-0.5f; }
    struct { UInt32 count; AudioBuffer buffers[3]; } in = {3, {{1, 2048, NULL}, {1, 2048, l}, {1, 2048, r}}};
    for (unsigned j=0;j<11;++j) capture(b,(AudioBufferList *)&in);
    float first[2048]; AudioBufferList out = {1, {{4, sizeof(first), first}}};
    render(b,0,&out);
    for (unsigned j=0;j<512;++j) {
        assert(fabs(first[j*4] + 0.5) < 1e-6 && fabs(first[j*4+2] - 0.25) < 1e-6);
        assert(first[j*4+1] == 0 && first[j*4+3] == 0);
    }
    int16_t a[512], z[512];
    struct { UInt32 count; AudioBuffer buffers[2]; } second = {2, {{1,sizeof(a),a},{1,sizeof(z),z}}};
    render(b,1,(AudioBufferList *)&second);
    assert(abs(a[0]-8192)<=1 && abs(z[0]+16384)<=1);
    PCMBridgeSetRenderingEnabled(b,false); memset(first,1,sizeof(first)); render(b,0,&out);
    for(unsigned j=0;j<2048;++j) assert(first[j]==0);
    PCMBridgeSetRenderingEnabled(b,true); out.mBuffers[0].mData = NULL; render(b,0,&out);
    assert(PCMBridgeGetStats(b).invalidBuffers == 1);
    PCMBridgeDestroy(b);

    b=bridge(48000,48000,8192); assert(b); fill(b,30,1,-1);
    assert(PCMBridgeGetStats(b).overflowFrames>0); // A stalled consumer cannot be overwritten.
    PCMBridgeDestroy(b);
    b=bridge(48000,48000,96000); assert(b);
    float target[1024]; out=(AudioBufferList){1,{{2,sizeof(target),target}}};
    render(b,0,&out); assert(PCMBridgeGetStats(b).underrunFrames==0); // priming
    fill(b,11,0.25f,-0.5f);
    for(unsigned j=0;j<20;++j) render(b,0,&out);
    assert(PCMBridgeGetStats(b).underrunFrames>0);
    for(unsigned j=0;j<1024;++j) assert(target[j]==0);
    PCMBridgeDestroy(b);
    assert(!bridge(NAN,48000,96000)); assert(!bridge(48000,48000,4800));
}
static void sharedTimelineImpulse(void) {
    PCMBridge *b=bridge(48000,48000,96000); assert(b);
    float samples[1024]={0}, first[1024], second[1024], next[1024];
    samples[200]=1; samples[201]=-0.5f;
    AudioBufferList in={1,{{2,sizeof(samples),samples}}}; capture(b,&in);
    memset(samples,0,sizeof(samples));
    for(unsigned j=0;j<10;++j) capture(b,&in);
    AudioBufferList out={1,{{2,sizeof(first),first}}}; render(b,0,&out);
    out.mBuffers[0].mData=next; render(b,0,&out); // Advance output 0 alone.
    out.mBuffers[0].mData=second; render(b,1,&out);
    assert(!memcmp(first,second,sizeof(first)));
    unsigned peak=0; for(unsigned j=1;j<512;++j) if(fabs(first[j*2])>fabs(first[peak*2])) peak=j;
    assert(peak==36 && first[peak*2]>0.9f);
    for(unsigned j=0;j<512;++j) assert(fabs(first[j*2+1]+first[j*2]*0.5f)<1e-6);
    PCMBridgeDestroy(b);
}
static void delayConversionAndCapacity(void) {
    uint32_t frames = 999;
    assert(PCMDelayFramesForMilliseconds(0,44100,&frames) && frames==0);
    assert(PCMDelayFramesForMilliseconds(1,44100,&frames) && frames==44);
    assert(PCMDelayFramesForMilliseconds(5,44100,&frames) && frames==221); // 220.5 -> 221
    assert(PCMDelayFramesForMilliseconds(0.03125,48000,&frames) && frames==2); // 1.5 -> 2
    assert(PCMDelayFramesForMilliseconds(160,44100,&frames) && frames==7056);
    assert(PCMDelayFramesForMilliseconds(160,48000,&frames) && frames==7680);
    assert(PCMDelayFramesForMilliseconds(1000,44100,&frames) && frames==44100);
    assert(PCMDelayFramesForMilliseconds(1000,48000,&frames) && frames==48000);
    double invalid[] = {-1, -INFINITY, NAN, INFINITY, 1000.001};
    for (unsigned i=0;i<sizeof(invalid)/sizeof(*invalid);++i) {
        frames=999;
        assert(!PCMDelayFramesForMilliseconds(invalid[i],48000,&frames) && frames==999);
    }
    double rates[] = {0,7999,192001,NAN,INFINITY};
    for (unsigned i=0;i<sizeof(rates)/sizeof(*rates);++i)
        assert(!PCMDelayFramesForMilliseconds(1,rates[i],&frames));
    for (unsigned rate=44100;rate<=48000;rate+=3900) {
        // Exact boundary includes unchanged 100 ms reserve, FIR and callback margin.
        uint32_t boundary=rate/10+rate+128+512;
        PCMBridge *b=sourceBridge(rate,rate,rate,boundary); assert(b);
        assert(!PCMBridgeConfigureDelays(b,1000,0));
        assert(!PCMBridgeConfigureDelays(b,0,1000));
        assert(PCMBridgeConfigureDelays(b,999,999));
        PCMBridgeDestroy(b);
        b=sourceBridge(rate,rate,rate,boundary+1); assert(b);
        assert(PCMBridgeConfigureDelays(b,1000,0));
        assert(PCMBridgeConfigureDelays(b,0,1000));
        for (unsigned i=0;i<sizeof(invalid)/sizeof(*invalid);++i) {
            assert(!PCMBridgeConfigureDelays(b,invalid[i],0));
            assert(!PCMBridgeConfigureDelays(b,0,invalid[i]));
        }
        PCMBridgeDestroy(b);
    }
}
// Reference: put the same fixture D source frames later into a zero-delay bridge.
// Agreement with delayed reads verifies sample order/amplitude/phase at both rates,
// including the existing sinc and servo; no assumption of bit-perfect SRC is made.
static float fixture(int64_t source) {
    if (source<256) return 0;
    if (source==300) return 0.8f;
    if (source<512) return 0;
    return (float)(0.15*sin(source*0.021)+0.05*cos(source*0.043));
}
static void delayTimeline(double sourceRate, double firstRate, double secondRate,
                          double firstMS, double secondMS, double ppm) {
    uint32_t delays[2];
    assert(PCMDelayFramesForMilliseconds(firstMS,sourceRate,&delays[0]));
    assert(PCMDelayFramesForMilliseconds(secondMS,sourceRate,&delays[1]));
    uint32_t longest=delays[0]>delays[1]?delays[0]:delays[1];
    uint32_t capacity=(uint32_t)(sourceRate/10)+longest+128+512+1;
    PCMBridge *b=sourceBridge(sourceRate,firstRate,secondRate,capacity); assert(b);
    PCMBridge *reference[2]={sourceBridge(sourceRate,firstRate,secondRate,capacity),
                             sourceBridge(sourceRate,firstRate,secondRate,capacity)};
    assert(reference[0] && reference[1]);
    assert(PCMBridgeConfigureDelays(b,firstMS,secondMS));
    double nextIn=0,nextOut[2]={0,0}, rates[2]={firstRate,secondRate};
    uint64_t source=0, compared[2]={0,0};
    float samples[128], actual[128], expected[128];
    AudioBufferList in={1,{{2,sizeof(samples),samples}}};
    AudioBufferList out={1,{{2,sizeof(actual),actual}}};
    while (fmin(nextIn,fmin(nextOut[0],nextOut[1]))<3.2) {
        if (nextIn<=nextOut[0] && nextIn<=nextOut[1]) {
            for (unsigned j=0;j<64;++j) { samples[j*2]=fixture(source+j); samples[j*2+1]=-samples[j*2]*0.5f; }
            capture(b,&in);
            for (unsigned i=0;i<2;++i) {
                for (unsigned j=0;j<64;++j) {
                    samples[j*2]=fixture((int64_t)(source+j)-delays[i]);
                    samples[j*2+1]=-samples[j*2]*0.5f;
                }
                capture(reference[i],&in);
            }
            source+=64; nextIn+=64/sourceRate;
        } else {
            unsigned index=nextOut[0]<=nextOut[1]?0:1;
            out.mBuffers[0].mData=actual; render(b,index,&out);
            for (unsigned i=0;i<2;++i) {
                out.mBuffers[0].mData=expected; render(reference[i],index,&out);
                if (i==index) for (unsigned j=0;j<128;++j) assert(fabs(actual[j]-expected[j])<2e-6);
            }
            for (unsigned j=0;j<64;++j) assert(fabs(actual[j*2+1]+actual[j*2]*0.5f)<1e-6);
            compared[index]+=64;
            nextOut[index]+=64/(rates[index]*(1+(index?-ppm:ppm)/1e6));
        }
    }
    PCMBridgeStats s=PCMBridgeGetStats(b);
    assert(compared[0]>firstRate*3 && compared[1]>secondRate*3);
    assert(!s.overflowFrames && !s.underrunFrames && !s.invalidBuffers);
    for (unsigned i=0;i<2;++i) PCMBridgeDestroy(reference[i]);
    PCMBridgeDestroy(b);
}
static void delayResetAndPriming(void) {
    PCMBridge *b=bridge(48000,48000,96000), *legacy=bridge(48000,48000,96000); assert(b && legacy);
    assert(PCMBridgeConfigureDelays(b,0,0));
    float samples[1024], actual[1024], expected[1024];
    for (unsigned j=0;j<512;++j) { samples[j*2]=fixture(j); samples[j*2+1]=-samples[j*2]*0.5f; }
    AudioBufferList in={1,{{2,sizeof(samples),samples}}}, out={1,{{2,sizeof(actual),actual}}};
    // Explicit zero must preserve legacy PCM and baseline priming exactly.
    for (unsigned block=0;block<10;++block) {
        capture(b,&in); capture(legacy,&in);
        for (unsigned i=0;i<2;++i) {
            out.mBuffers[0].mData=actual; render(b,i,&out);
            out.mBuffers[0].mData=expected; render(legacy,i,&out);
            assert(!memcmp(actual,expected,sizeof(actual)));
            if (block<9) for (unsigned j=0;j<1024;++j) assert(actual[j]==0);
        }
    }
    assert(PCMBridgeGetStats(b).firstFrames==512);
    // Failed pair validation must neither reset progress nor partially apply output 0.
    assert(!PCMBridgeConfigureDelays(b,100,NAN));
    assert(PCMBridgeGetStats(b).firstFrames==512);
    out.mBuffers[0].mData=actual; render(b,0,&out);
    out.mBuffers[0].mData=expected; render(legacy,0,&out);
    assert(!memcmp(actual,expected,sizeof(actual)));
    assert(PCMBridgeConfigureDelays(b,1,0));
    PCMBridgeStats s=PCMBridgeGetStats(b); assert(!s.inputFrames && !s.firstFrames && !s.secondFrames);
    // Reset is repeatable and retains delays. Initial partial-callback silence must
    // not move the other output's read cursor; its first impulse remains unchanged.
    float saved[1024];
    for (unsigned attempt=0;attempt<2;++attempt) {
        PCMBridgeReset(b);
        out.mBuffers[0].mData=actual; memset(actual,1,sizeof(actual)); render(b,0,&out);
        for (unsigned j=0;j<1024;++j) assert(actual[j]==0);
        assert(!PCMBridgeGetStats(b).underrunFrames);
        for (unsigned block=0;block<11;++block) capture(b,&in);
        render(b,0,&out);
        for (unsigned j=0;j<48*2;++j) assert(actual[j]==0);
        unsigned peak=0;
        for (unsigned j=1;j<512;++j) if (fabs(actual[j*2])>fabs(actual[peak*2])) peak=j;
        assert(peak==284 && actual[peak*2]>0.7f); // (300 - 64) + 48
        if (!attempt) memcpy(saved,actual,sizeof(saved)); else assert(!memcmp(saved,actual,sizeof(saved)));
        render(b,0,&out); render(b,1,&out);
        peak=0;
        for (unsigned j=1;j<512;++j) if (fabs(actual[j*2])>fabs(actual[peak*2])) peak=j;
        assert(peak==236 && actual[peak*2]>0.7f);
        for (unsigned j=0;j<25;++j) render(b,0,&out);
        assert(PCMBridgeGetStats(b).underrunFrames>0);
        for (unsigned j=0;j<1024;++j) assert(actual[j]==0); // no stale replay
    }
    PCMBridgeSetRenderingEnabled(b,false); PCMBridgeReset(b);
    fill(b,11,1,-1); assert(!PCMBridgeGetStats(b).inputFrames); // reset retains gate
    PCMBridgeSetRenderingEnabled(b,true);
    assert(PCMBridgeConfigureDelays(b,0,0)); // controlled reinitialization
    render(b,0,&out);
    for (unsigned j=0;j<1024;++j) assert(actual[j]==0);
    PCMBridgeDestroy(b); PCMBridgeDestroy(legacy);
}
static void delayedStarvationAndOverflow(void) {
    PCMBridge *b=bridge(48000,48000,8192); assert(b);
    assert(PCMBridgeConfigureDelays(b,50,0));
    assert(!PCMBridgeConfigureDelays(b,1000,0));
    fill(b,16,0.25f,-0.5f); // Full capacity, with both consumers at source origin.
    assert(PCMBridgeGetStats(b).inputFrames==8192);
    fill(b,1,1,1);
    assert(PCMBridgeGetStats(b).overflowFrames==512);
    float samples[1024]; AudioBufferList out={1,{{2,sizeof(samples),samples}}};
    // Advancing only output 0 must never release output 1's unread PCM.
    for (unsigned j=0;j<25;++j) render(b,0,&out);
    assert(PCMBridgeGetStats(b).underrunFrames>0);
    fill(b,1,1,1); assert(PCMBridgeGetStats(b).overflowFrames==1024);
    render(b,1,&out);
    for (unsigned j=0;j<512;++j) {
        assert(fabs(samples[j*2]-0.25)<1e-6 && fabs(samples[j*2+1]+0.5)<1e-6);
    }
    PCMBridgeDestroy(b);
    b=bridge(48000,48000,96000); assert(b);
    assert(PCMBridgeConfigureDelays(b,1000,0)); fill(b,11,0.25f,-0.5f);
    // Planned leading silence consumes no source data and is not an underrun,
    // even if capture pauses during the delay interval.
    for (unsigned j=0;j<90;++j) {
        render(b,0,&out);
        for (unsigned k=0;k<1024;++k) assert(samples[k]==0);
    }
    assert(!PCMBridgeGetStats(b).underrunFrames);
    for (unsigned j=0;j<30;++j) render(b,0,&out);
    assert(PCMBridgeGetStats(b).underrunFrames>0);
    for (unsigned k=0;k<1024;++k) assert(samples[k]==0);
    // New input resumes after the held data, without stale ring contents.
    fill(b,1,-0.125f,0.375f); render(b,0,&out);
    // Allow the retained FIR tail and 128-tap transition to pass first.
    assert(fabs(samples[400]+0.125)<1e-6 && fabs(samples[401]-0.375)<1e-6);
    PCMBridgeDestroy(b);
}
// Event scheduling models independent hardware clocks, rates, block sizes and ring wrap.
// Tone power verifies passband/anti-alias behavior without assuming bit-exact SRC.
static double simulate(double tone, double firstRate, double ppm, double duration) {
    PCMBridge *b=bridge(firstRate,48000,96000); assert(b);
    double nextIn=0,nextA=0,nextB=0, power=0; uint64_t source=0, measured=0;
    float samples[1024], target[1024];
    AudioBufferList in={1,{{2,sizeof(samples),samples}}}, out={1,{{2,sizeof(target),target}}};
    while(fmin(nextIn,fmin(nextA,nextB))<duration) {
        if(nextIn<=nextA && nextIn<=nextB) {
            for(unsigned j=0;j<512;++j) { float x=(float)(0.5*sin(2*M_PI*tone*(source+j)/48000)); samples[j*2]=x; samples[j*2+1]=-x; }
            capture(b,&in); source+=512; nextIn+=512.0/48000;
        } else {
            unsigned index=nextA<=nextB?0:1; double time=index?nextB:nextA;
            render(b,index,&out);
            if(time>1 && index==0) for(unsigned j=0;j<512;++j) {
                assert(fabs(target[j*2]+target[j*2+1])<1e-6); // stereo preserved
                power+=target[j*2]*target[j*2]; measured++;
            }
            if(index==0) nextA+=512.0/(firstRate*(1+ppm/1e6)); else nextB+=512.0/(48000*(1-ppm/1e6));
        }
    }
    PCMBridgeStats s=PCMBridgeGetStats(b);
    assert(s.firstFrames>0 && s.secondFrames>0 && !s.overflowFrames && !s.underrunFrames && !s.invalidBuffers);
    PCMBridgeDestroy(b); return sqrt(power/measured);
}
// Three actual threads exercise release/acquire ownership of shared sample storage.
// Barriers only belong to this test; production callbacks never wait.
typedef struct { _Atomic unsigned arrived, generation; } TestBarrier;
static void barrierWait(TestBarrier *b) {
    unsigned generation=atomic_load(&b->generation);
    if(atomic_fetch_add(&b->arrived,1)==2) { atomic_store(&b->arrived,0); atomic_fetch_add(&b->generation,1); }
    else while(atomic_load(&b->generation)==generation) sched_yield();
}
typedef struct { PCMBridge *b; TestBarrier *barrier; unsigned role; } ThreadContext;
static void *threadRun(void *raw) {
    ThreadContext *c=raw; float samples[1024];
    for(unsigned j=0;j<512;++j) { samples[j*2]=0.25f; samples[j*2+1]=-0.5f; }
    AudioBufferList list={1,{{2,sizeof(samples),samples}}};
    for(unsigned j=0;j<500;++j) {
        barrierWait(c->barrier);
        if(c->role==0) capture(c->b,&list); else render(c->b,c->role-1,&list);
        barrierWait(c->barrier);
    }
    return NULL;
}
static void concurrentWrap(bool delayed) {
    PCMBridge *b=bridge(48000,48000,96000); assert(b); fill(b,11,0.25f,-0.5f);
    assert(PCMBridgeConfigureEqualizer(b,0,(PCMEqualizerSettings){true,3,0,0}));
    assert(PCMBridgeConfigureEqualizer(b,1,(PCMEqualizerSettings){true,0,-2,1}));
    if (delayed) { assert(PCMBridgeConfigureDelays(b,1000,160)); fill(b,11,0.25f,-0.5f); }
    TestBarrier barrier={0}; pthread_t threads[3]; ThreadContext contexts[3];
    for(unsigned j=0;j<3;++j) { contexts[j]=(ThreadContext){b,&barrier,j}; assert(!pthread_create(&threads[j],NULL,threadRun,&contexts[j])); }
    for(unsigned j=0;j<3;++j) assert(!pthread_join(threads[j],NULL));
    PCMBridgeStats s=PCMBridgeGetStats(b);
    assert(!s.underrunFrames && !s.overflowFrames && !s.invalidBuffers && s.firstFrames==256000 && s.secondFrames==256000);
    PCMBridgeDestroy(b);
}

static void equalizerBypassFlatAndValidation(void) {
    PCMBridge *reference=bridge(48000,48000,96000), *bypass=bridge(48000,48000,96000),
        *flat=bridge(48000,48000,96000); assert(reference && bypass && flat);
    assert(PCMBridgeConfigureEqualizer(bypass,0,(PCMEqualizerSettings){false,6,-12,-12}));
    assert(PCMBridgeConfigureEqualizer(flat,0,(PCMEqualizerSettings){true,0,0,0}));
    assert(!PCMBridgeConfigureEqualizer(bypass,2,(PCMEqualizerSettings){true,0,0,0}));
    assert(!PCMBridgeConfigureEqualizer(bypass,0,(PCMEqualizerSettings){true,NAN,0,0}));
    assert(!PCMBridgeConfigureEqualizer(bypass,0,(PCMEqualizerSettings){true,6.01,0,0}));
    assert(!PCMBridgeConfigureEqualizer(bypass,0,(PCMEqualizerSettings){true,0,-12.01,0}));
    assert(!PCMBridgeConfigureEqualizer(bypass,0,(PCMEqualizerSettings){true,0,0,INFINITY}));
    PCMBridge *bounds=bridge(48000,48000,96000); assert(bounds);
    PCMEqualizerSettings valid[]={{true,-6,-12,-12},{true,6,6,6},{false,-6,-12,-12}};
    PCMEqualizerSettings invalid[]={{true,-6.01,0,0},{true,6.01,0,0},
        {true,0,-12.01,0},{true,0,6.01,0},{true,0,0,-12.01},{true,0,0,6.01},
        {true,NAN,0,0},{true,0,NAN,0},{true,0,0,NAN},
        {true,INFINITY,0,0},{true,0,-INFINITY,0},{true,0,0,INFINITY}};
    for(unsigned index=0;index<2;++index) {
        for(unsigned j=0;j<sizeof(valid)/sizeof(valid[0]);++j)
            assert(PCMBridgeConfigureEqualizer(bounds,index,valid[j]));
        for(unsigned j=0;j<sizeof(invalid)/sizeof(invalid[0]);++j) {
            assert(!PCMBridgeConfigureEqualizer(bypass,index,invalid[j]));
            invalid[j].enabled=false;
            assert(!PCMBridgeConfigureEqualizer(bypass,index,invalid[j]));
            invalid[j].enabled=true;
        }
    }
    PCMBridgeDestroy(bounds);
    float inputSamples[1024], a[1024], z[1024];
    AudioBufferList input={1,{{2,sizeof(inputSamples),inputSamples}}};
    AudioBufferList out={1,{{2,sizeof(a),a}}};
    for(unsigned block=0;block<70;++block) {
        for(unsigned j=0;j<512;++j) {
            double t=(block*512+j)/48000.0;
            inputSamples[j*2]=(float)(0.4*sin(2*M_PI*937*t)+0.1*cos(2*M_PI*113*t));
            inputSamples[j*2+1]=(float)(-0.3*sin(2*M_PI*601*t));
        }
        capture(reference,&input); capture(bypass,&input); capture(flat,&input);
        for(unsigned i=0;i<2;++i) {
            out.mBuffers[0].mData=a; render(reference,i,&out);
            out.mBuffers[0].mData=z; render(bypass,i,&out); assert(!memcmp(a,z,sizeof(a)));
            out.mBuffers[0].mData=z; render(flat,i,&out); assert(!memcmp(a,z,sizeof(a)));
        }
    }
    PCMBridgeDestroy(reference); PCMBridgeDestroy(bypass); PCMBridgeDestroy(flat);
}

static double equalizerToneRMS(double rate, double frequency, PCMEqualizerSettings settings,
    double amplitude, double *peakOut) {
    PCMBridge *b=sourceBridge(rate,rate,rate,96000); assert(b);
    assert(PCMBridgeConfigureEqualizer(b,0,settings));
    float inputSamples[1024], outputSamples[1024];
    AudioBufferList input={1,{{2,sizeof(inputSamples),inputSamples}}};
    AudioBufferList output={1,{{2,sizeof(outputSamples),outputSamples}}};
    double energy=0, peak=0; uint64_t count=0; uint64_t sourceFrame=0;
    for(unsigned block=0;block<100;++block) {
        for(unsigned j=0;j<512;++j) {
            double phase=2*M_PI*frequency*(sourceFrame+j)/rate;
            inputSamples[j*2]=(float)(amplitude*sin(phase));
            inputSamples[j*2+1]=(float)(-0.4*amplitude*sin(phase));
        }
        sourceFrame+=512; capture(b,&input); render(b,0,&output);
        for(unsigned j=0;j<512;++j) {
            assert(isfinite(outputSamples[j*2]) && isfinite(outputSamples[j*2+1]));
            peak=fmax(peak,fabs(outputSamples[j*2]));
            if(block>=40) { energy+=(double)outputSamples[j*2]*outputSamples[j*2]; ++count; }
        }
    }
    PCMBridgeStats stats=PCMBridgeGetStats(b);
    assert(stats.firstFrames>0 && !stats.underrunFrames && !stats.overflowFrames && !stats.invalidBuffers);
    PCMBridgeDestroy(b);
    if(peakOut) *peakOut=peak;
    return sqrt(energy/count);
}

static void equalizerFrequencyResponse(void) {
    PCMEqualizerSettings flat={true,0,0,0};
    double base=equalizerToneRMS(48000,40,flat,0.2,NULL);
    assert(equalizerToneRMS(48000,40,(PCMEqualizerSettings){true,6,0,0},0.2,NULL)>base*1.75);
    assert(equalizerToneRMS(48000,40,(PCMEqualizerSettings){true,-6,0,0},0.2,NULL)<base*0.60);
    base=equalizerToneRMS(48000,1000,flat,0.2,NULL);
    assert(equalizerToneRMS(48000,1000,(PCMEqualizerSettings){true,0,6,0},0.2,NULL)>base*1.75);
    assert(equalizerToneRMS(48000,1000,(PCMEqualizerSettings){true,0,-6,0},0.2,NULL)<base*0.60);
    base=equalizerToneRMS(48000,16000,flat,0.2,NULL);
    assert(equalizerToneRMS(48000,16000,(PCMEqualizerSettings){true,0,0,6},0.2,NULL)>base*1.75);
    assert(equalizerToneRMS(48000,16000,(PCMEqualizerSettings){true,0,0,-6},0.2,NULL)<base*0.60);
    // The coefficient centers are designed in each output's own sample-rate domain.
    base=equalizerToneRMS(44100,1000,flat,0.2,NULL);
    assert(equalizerToneRMS(44100,1000,(PCMEqualizerSettings){true,0,6,0},0.2,NULL)>base*1.75);
    base=equalizerToneRMS(44100,12000,flat,0.2,NULL);
    assert(equalizerToneRMS(44100,12000,(PCMEqualizerSettings){true,0,0,6},0.2,NULL)>base*1.65);
    for(unsigned i=0;i<2;++i) {
        double rate=i==0 ? 44100 : 48000;
        double midBase=equalizerToneRMS(rate,1000,flat,0.2,NULL);
        double mid=equalizerToneRMS(rate,1000,(PCMEqualizerSettings){true,0,-12,0},0.2,NULL)/midBase;
        double trebleBase=equalizerToneRMS(rate,16000,flat,0.2,NULL);
        double treble=equalizerToneRMS(rate,16000,(PCMEqualizerSettings){true,0,0,-12},0.2,NULL)/trebleBase;
        assert(fabs(mid-pow(10.0,-12.0/20.0))<0.005);
        assert(treble>0.23 && treble<0.33); // Shelf approaches -12 dB above its fixed 8 kHz center.
        printf("EQ -12 dB attenuation at %.0f Hz: Mid RMS ratio=%.6f, Treble RMS ratio=%.6f\n",rate,mid,treble);
    }
}

static double dualOutputToneRMS(unsigned index, PCMEqualizerSettings first, PCMEqualizerSettings second) {
    PCMBridge *b=bridge(48000,48000,96000); assert(b);
    assert(PCMBridgeConfigureEqualizer(b,0,first));
    assert(PCMBridgeConfigureEqualizer(b,1,second));
    float inputSamples[1024], firstSamples[1024], secondSamples[1024];
    AudioBufferList input={1,{{2,sizeof(inputSamples),inputSamples}}};
    AudioBufferList out={1,{{2,sizeof(firstSamples),firstSamples}}};
    double energy=0; uint64_t count=0;
    for(unsigned block=0;block<100;++block) {
        for(unsigned j=0;j<512;++j) {
            double t=(block*512+j)/48000.0;
            inputSamples[j*2]=(float)(0.2*sin(2*M_PI*40*t)); inputSamples[j*2+1]=0;
        }
        capture(b,&input);
        out.mBuffers[0].mData=firstSamples; render(b,0,&out);
        out.mBuffers[0].mData=secondSamples; render(b,1,&out);
        if(block>=40) for(unsigned j=0;j<512;++j) {
            float sample=index?secondSamples[j*2]:firstSamples[j*2];
            assert(isfinite(sample)); energy+=(double)sample*sample; ++count;
        }
    }
    PCMBridgeDestroy(b);
    return sqrt(energy/count);
}

static void equalizerOutputAndStereoIsolation(void) {
    double first=dualOutputToneRMS(0,(PCMEqualizerSettings){true,6,0,0},
        (PCMEqualizerSettings){true,-6,0,0});
    double second=dualOutputToneRMS(1,(PCMEqualizerSettings){true,6,0,0},
        (PCMEqualizerSettings){true,-6,0,0});
    assert(first>second*2.5); // Opposite settings affect their own output only.

    PCMBridge *b=bridge(48000,48000,96000); assert(b);
    assert(PCMBridgeConfigureEqualizer(b,0,(PCMEqualizerSettings){true,6,0,0}));
    float inputSamples[1024], outputSamples[1024];
    AudioBufferList input={1,{{2,sizeof(inputSamples),inputSamples}}};
    AudioBufferList output={1,{{2,sizeof(outputSamples),outputSamples}}};
    double leftEnergy=0,rightEnergy=0; uint64_t count=0;
    for(unsigned block=0;block<100;++block) {
        for(unsigned j=0;j<512;++j) {
            double t=(block*512+j)/48000.0;
            inputSamples[j*2]=(float)(0.2*sin(2*M_PI*40*t));
            inputSamples[j*2+1]=(float)(0.2*sin(2*M_PI*5000*t));
        }
        capture(b,&input); render(b,0,&output);
        if(block>=40) for(unsigned j=0;j<512;++j) {
            assert(isfinite(outputSamples[j*2]) && isfinite(outputSamples[j*2+1]));
            leftEnergy+=(double)outputSamples[j*2]*outputSamples[j*2];
            rightEnergy+=(double)outputSamples[j*2+1]*outputSamples[j*2+1]; ++count;
        }
    }
    assert(sqrt(leftEnergy/count)>sqrt(rightEnergy/count)*1.6); // L=40 Hz remains L; R=5 kHz remains R.

    // Reset clears both channel histories and timeline while retaining the EQ request.
    float firstPass[1024], secondPass[1024];
    PCMBridgeReset(b);
    uint64_t sourceFrame=0;
    for(unsigned block=0;block<80;++block) {
        for(unsigned j=0;j<512;++j) {
            double t=(sourceFrame+j)/48000.0;
            inputSamples[j*2]=(float)(0.2*sin(2*M_PI*120*t)); inputSamples[j*2+1]=(float)(0.2*sin(2*M_PI*5000*t));
        }
        sourceFrame+=512; capture(b,&input); output.mBuffers[0].mData=firstPass; render(b,0,&output);
    }
    PCMBridgeReset(b); sourceFrame=0;
    for(unsigned block=0;block<80;++block) {
        for(unsigned j=0;j<512;++j) {
            double t=(sourceFrame+j)/48000.0;
            inputSamples[j*2]=(float)(0.2*sin(2*M_PI*120*t)); inputSamples[j*2+1]=(float)(0.2*sin(2*M_PI*5000*t));
        }
        sourceFrame+=512; capture(b,&input); output.mBuffers[0].mData=secondPass; render(b,0,&output);
    }
    assert(!memcmp(firstPass,secondPass,sizeof(firstPass)));
    PCMBridgeDestroy(b);
}

static void equalizerLatencyHeadroomAndFiniteSafety(void) {
    PCMBridge *b=bridge(48000,48000,96000); assert(b);
    assert(PCMBridgeConfigureEqualizer(b,0,(PCMEqualizerSettings){true,6,0,0}));
    float impulse[1024]={0}, filtered[1024], bypass[1024]; impulse[200*2]=1;
    AudioBufferList input={1,{{2,sizeof(impulse),impulse}}};
    AudioBufferList output={1,{{2,sizeof(filtered),filtered}}};
    for(unsigned j=0;j<11;++j) capture(b,&input);
    output.mBuffers[0].mData=filtered; render(b,0,&output);
    output.mBuffers[0].mData=bypass; render(b,1,&output);
    unsigned filteredStart=512,bypassStart=512;
    for(unsigned j=0;j<512;++j) {
        if(filteredStart==512 && filtered[j*2]!=0) filteredStart=j;
        if(bypassStart==512 && bypass[j*2]!=0) bypassStart=j;
    }
    assert(filteredStart==bypassStart); // Biquads add no sample buffering or lookahead.
    PCMBridgeDestroy(b);

    double peak=0;
    equalizerToneRMS(48000,1000,(PCMEqualizerSettings){true,6,6,6},0.8,&peak);
    assert(peak>0.999 && peak<=1.0); // Active EQ hard-clips peaks; it does not guarantee distortion-free audio.

    b=bridge(48000,48000,96000); assert(b);
    assert(PCMBridgeConfigureEqualizer(b,0,(PCMEqualizerSettings){true,6,3,6}));
    float inputSamples[1024], outputSamples[1024];
    for(unsigned j=0;j<512;++j) { inputSamples[j*2]=0.1f; inputSamples[j*2+1]=-0.1f; }
    inputSamples[120]=NAN;
    AudioBufferList nanInput={1,{{2,sizeof(inputSamples),inputSamples}}};
    output.mBuffers[0].mData=outputSamples; output.mBuffers[0].mDataByteSize=sizeof(outputSamples);
    for(unsigned block=0;block<20;++block) { capture(b,&nanInput); render(b,0,&output); }
    for(unsigned j=0;j<1024;++j) assert(isfinite(outputSamples[j]));
    PCMBridgeDestroy(b);
}

static void equalizerOtherRates(void) {
    PCMBridge *b=sourceBridge(48000,8000,192000,96000); assert(b);
    assert(PCMBridgeConfigureEqualizer(b,0,(PCMEqualizerSettings){true,3,-12,-12}));
    assert(PCMBridgeConfigureEqualizer(b,1,(PCMEqualizerSettings){true,-3,-12,-12}));
    float inputSamples[1024], firstSamples[1024], secondSamples[1024];
    for(unsigned j=0;j<512;++j) { inputSamples[j*2]=0.2f; inputSamples[j*2+1]=-0.1f; }
    AudioBufferList input={1,{{2,sizeof(inputSamples),inputSamples}}};
    AudioBufferList output={1,{{2,sizeof(firstSamples),firstSamples}}};
    for(unsigned j=0;j<12;++j) capture(b,&input);
    output.mBuffers[0].mData=firstSamples; render(b,0,&output);
    output.mBuffers[0].mData=secondSamples; render(b,1,&output);
    for(unsigned j=0;j<1024;++j) assert(isfinite(firstSamples[j]) && isfinite(secondSamples[j]));
    PCMBridgeDestroy(b);
}

int main(void) {
    mappingAndSafety(); sharedTimelineImpulse(); gatedCallbackLifetime(); concurrentWrap(false); concurrentWrap(true);
    delayConversionAndCapacity(); delayResetAndPriming(); delayedStarvationAndOverflow();
    delayTimeline(48000,48000,48000,0,0,0);
    delayTimeline(48000,48000,48000,5,160,0);
    delayTimeline(48000,44100,48000,1000,160,1000);
    delayTimeline(44100,48000,44100,5,1000,-1000);
    delayTimeline(44100,44100,44100,1000,0,0);
    double pass=simulate(1000,44100,1000,20), stop=simulate(23500,44100,-1000,3);
    double upper=simulate(20000,44100,0,3);
    assert(fabs(pass-sqrt(0.125))<0.002 && stop<0.001 && fabs(upper-sqrt(0.125))<0.02);
    assert(fabs(simulate(1000,96000,-1000,3)-sqrt(0.125))<0.002);
    equalizerBypassFlatAndValidation(); equalizerFrequencyResponse(); equalizerOutputAndStereoIsolation();
    equalizerLatencyHeadroomAndFiniteSafety(); equalizerOtherRates();
    printf("PCMBridgeTests: PASS (PCM delay/SRC/drift regressions; EQ bypass/flat, 3-band boost/cut, output/stereo isolation, reset, 8/44.1/48/192 kHz, clipping and finite safety; SRC RMS pass=%f stop=%f upper=%f)\n",pass,stop,upper);
}
