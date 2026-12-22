/* tulip GPU stage: MPSCNNConvolution on the phone's GPU against the same sum done by the processor.
 * usage: lvcnn [text]          only the cases whose line has the text
 * The reference translator (Iridium) cannot make MPS' cnnConvArray kernels: their texture slots hang on function constants.
 * A convolution is easy to do by hand instead, and this way MPS' own choice of kernel, weights and constants is tested too.
 * "clamp" asks for MPSImageEdgeModeClamp and expects the zero edge all the same: the cnnConvArray kernels have one sampler of their
 * own, clamp_to_zero, and neither their constants nor their parameters (cnnConvArrayParams) tell of an edge mode.
 * To get a Metal device the program must have a name of boot-arg lv_metal_procs: copy it as "nebulad". */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#include <math.h>

#define SW 40
#define SH 24

static uint32_t seed;

static float
rnd(void)
{
	seed = seed * 1664525u + 1013904223u;
	return (float)(seed >> 8) / 8388608.0f - 1;
}

static bool
one(id<MTLDevice> dev, id<MTLCommandQueue> q, const char *only, int k, int in, int out, int stride, int groups, int neuron, int clamp)
{
	char line[128];
	snprintf(line, sizeof(line), "%dx%d %d->%d stride %d groups %d neuron %d %s", k, k, in, out, stride, groups, neuron,
	    clamp ? "clamp" : "zero");
	if (only != NULL && strstr(line, only) == NULL) {
		return true;
	}
	seed = (uint32_t)(k * 31 + in * 7 + out * 131 + stride * 3 + neuron);
	const int gi = in / groups, dw = SW / stride, dh = SH / stride;
	NSMutableData *w = [NSMutableData dataWithLength:(size_t)(out * k * k * gi) * 4], *b = [NSMutableData dataWithLength:(size_t)out * 4];
	float *wp = w.mutableBytes, *bp = b.mutableBytes;
	for (int i = 0; i < out * k * k * gi; i++) {
		wp[i] = rnd() * 0.5f;
	}
	for (int i = 0; i < out; i++) {
		bp[i] = rnd();
	}
	MPSCNNConvolutionDescriptor *d = [MPSCNNConvolutionDescriptor cnnConvolutionDescriptorWithKernelWidth:(NSUInteger)k
	    kernelHeight:(NSUInteger)k inputFeatureChannels:(NSUInteger)in outputFeatureChannels:(NSUInteger)out];
	d.strideInPixelsX = d.strideInPixelsY = (NSUInteger)stride;
	d.groups = (NSUInteger)groups;
	if (neuron) {
		d.fusedNeuronDescriptor = [MPSNNNeuronDescriptor cnnNeuronDescriptorWithType:(MPSCNNNeuronType)neuron a:0.25f b:0.5f];
	}
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
	MPSCNNConvolution *c = [[MPSCNNConvolution alloc] initWithDevice:dev convolutionDescriptor:d kernelWeights:wp biasTerms:bp
	    flags:MPSCNNConvolutionFlagsNone];
#pragma clang diagnostic pop
	if (c == nil) {
		printf("NONE %s\n", line);
		return false;
	}
	c.edgeMode = clamp ? MPSImageEdgeModeClamp : MPSImageEdgeModeZero;
	MPSImage *si = [[MPSImage alloc] initWithDevice:dev imageDescriptor:[MPSImageDescriptor
	    imageDescriptorWithChannelFormat:MPSImageFeatureChannelFormatFloat16 width:SW height:SH featureChannels:(NSUInteger)in]];
	MPSImage *di = [[MPSImage alloc] initWithDevice:dev imageDescriptor:[MPSImageDescriptor
	    imageDescriptorWithChannelFormat:MPSImageFeatureChannelFormatFloat16 width:(NSUInteger)dw height:(NSUInteger)dh
	    featureChannels:(NSUInteger)out]];
	NSMutableData *s = [NSMutableData dataWithLength:(size_t)(SW * SH * in) * 2], *r = [NSMutableData dataWithLength:(size_t)(dw * dh * out) * 2];
	__fp16 *sp = s.mutableBytes, *rp = r.mutableBytes;
	for (int i = 0; i < SW * SH * in; i++) {
		sp[i] = (__fp16)rnd();
	}
	[si writeBytes:sp dataLayout:MPSDataLayoutHeightxWidthxFeatureChannels imageIndex:0];
	id<MTLCommandBuffer> cb = [q commandBuffer];
	const CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
	[c encodeToCommandBuffer:cb sourceImage:si destinationImage:di];
	[cb commit];
	[cb waitUntilCompleted];
	const double ms = (CFAbsoluteTimeGetCurrent() - t0) * 1e3;
	[di readBytes:rp dataLayout:MPSDataLayoutHeightxWidthxFeatureChannels imageIndex:0];
	double worst = 0, sum = 0;
	int bad = 0, other = 0, wx = 0, wy = 0, wo = 0;
	for (int y = 0; y < dh; y++) {
		for (int x = 0; x < dw; x++) {
			for (int o = 0; o < out; o++) {
				double both[2] = { bp[o], bp[o] };      /* with a zero edge, with a clamped one */
				const int g0 = o / (out / groups) * gi;
				for (int ky = 0; ky < k; ky++) {
					for (int kx = 0; kx < k; kx++) {
						const int ox = x * stride + kx - k / 2, oy = y * stride + ky - k / 2;
						const int sx = MIN(MAX(ox, 0), SW - 1), sy = MIN(MAX(oy, 0), SH - 1);
						double t = 0;
						for (int i = 0; i < gi; i++) {
							t += (double)wp[((o * k + ky) * k + kx) * gi + i] * (double)sp[(sy * SW + sx) * in + g0 + i];
						}
						both[1] += t;
						both[0] += sx == ox && sy == oy ? t : 0;
					}
				}
				for (int m = 0; m < 2; m++) {
					if (neuron == MPSCNNNeuronTypeReLU && both[m] < 0) {
						both[m] *= 0.25;
					} else if (neuron == MPSCNNNeuronTypeSigmoid) {
						both[m] = 1 / (1 + exp(-both[m]));
					}
				}
				const double got = (double)rp[(y * dw + x) * out + o], v = both[0], e = fabs(v - got);
				other += !(fabs(both[1] - got) < 0.03);
				sum += fabs(v);
				bad += !(e < 0.03);
				if (!(e <= worst)) {
					worst = e;
					wx = x, wy = y, wo = o;
				}
			}
		}
	}
	printf("%s %s: %d of %d wrong, worst %.4f at %d,%d channel %d, mean %.3f, %.1f ms%s%s\n", bad ? "BAD " : "OK  ", line, bad, dw * dh * out,
	    worst, wx, wy, wo, sum / (dw * dh * out), ms, cb.error != nil ? " (command buffer error)" : "",
	    bad && !other ? ", all as with a clamped edge" : "");
	fflush(stdout);
	return bad == 0;
}

int
main(int argc, char **argv)
{
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		const char *only = argc > 1 ? argv[1] : NULL;
		if (dev == nil || !MPSSupportsMTLDevice(dev)) {
			printf("no device, or not one for MPS (%s)\n", dev.name.UTF8String ?: "none");
			return 2;
		}
		id<MTLCommandQueue> q = [dev newCommandQueue];
		static const int ch[][2] = { { 4, 4 }, { 8, 8 }, { 3, 8 }, { 3, 16 }, { 8, 4 }, { 8, 16 }, { 16, 8 }, { 12, 12 }, { 16, 32 }, { 32, 16 }, { 24, 40 } };
		int all = 0, good = 0;
		for (int k = 1; k <= 7; k += 2) {
			for (unsigned i = 0; i < sizeof(ch) / sizeof(ch[0]); i++) {
				for (int stride = 1; stride <= 2; stride++) {
					@autoreleasepool {
						all++;
						good += one(dev, q, only, k, ch[i][0], ch[i][1], stride, 1,
						    (k + i) % 3 == 0 ? 0 : (k + i) % 3 == 1 ? MPSCNNNeuronTypeReLU : MPSCNNNeuronTypeSigmoid, (i ^ (unsigned)stride) & 1);
					}
				}
			}
		}
		for (int k = 3; k <= 5; k += 2) {
			all += 2;
			good += one(dev, q, only, k, 8, 8, 1, 2, 0, 0);
			good += one(dev, q, only, k, 16, 16, 2, 4, 1, 0);
		}
		printf("%d of %d good\n", good, all);
		return good != all;
	}
}
