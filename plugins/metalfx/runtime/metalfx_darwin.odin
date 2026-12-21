#+build darwin
package metalfx

import "core:fmt"
import NS "core:sys/darwin/Foundation"
import objc "core:sys/darwin/ObjectiveC"
import MTL "vendor:darwin/Metal"
import MFX "vendor:darwin/MetalFX"

// Whether the device has the temporal scaler of MetalFX.
@(private)
metalfx_supported :: proc(device:rawptr) -> bool {
    if device==nil {return false}
    return MFX.TemporalScalerDescriptor.supportsDevice((^MTL.Device)(device))
}

// The scaler of a frame: its textures as the renderer makes them (RGBA16
// float image, 32-bit float reversed depth, RG16 float motion, R8 coverage),
// the scales of input it takes from what the frame draws of its input, and the
// usage it needs of each texture, which those of the renderer have. A problem
// that says why there is none.
@(private)
metalfx_scaler_make :: proc(device:rawptr,frame:Metalfx_Frame) -> (made:Metalfx_Scaler,problem:string) {
    NS.scoped_autoreleasepool()
    if device==nil {return {},"no Metal device"}
    gpu:=(^MTL.Device)(device)
    supported_min,supported_max:f32
    if metalfx_responds("supportedInputContentMaxScaleForDevice:",class_method=true) {
        supported_min=MFX.TemporalScalerDescriptor.supportedInputContentMinScaleForDevice(gpu)
        supported_max=MFX.TemporalScalerDescriptor.supportedInputContentMaxScaleForDevice(gpu)
    }
    least,most,ok:=metalfx_content_scales(frame,supported_min,supported_max)
    if !ok {return {},fmt.tprintf("the device scales no image of %dx%d to %dx%d",frame.input.x,frame.input.y,frame.output.x,frame.output.y)}
    desc:=MFX.TemporalScalerDescriptor.alloc()->init()
    defer desc->release()
    desc->setInputWidth(NS.UInteger(frame.input.x))
    desc->setInputHeight(NS.UInteger(frame.input.y))
    desc->setOutputWidth(NS.UInteger(frame.output.x))
    desc->setOutputHeight(NS.UInteger(frame.output.y))
    desc->setColorTextureFormat(.RGBA16Float)
    desc->setDepthTextureFormat(.Depth32Float)
    desc->setMotionTextureFormat(.RG16Float)
    desc->setOutputTextureFormat(.RGBA16Float)
    // The image is in render units before the exposure of the view: the scaler weighs its history by an exposure of its own.
    desc->setAutoExposureEnabled(true)
    if metalfx_responds("setInputContentPropertiesEnabled:") {
        desc->setInputContentPropertiesEnabled(true)
        desc->setInputContentMinScale(least)
        desc->setInputContentMaxScale(most)
    } else {
        // A fixed-size scaler has no way to describe a smaller drawn region.
        most=max(f32(frame.output.x)/f32(frame.input.x),f32(frame.output.y)/f32(frame.input.y))
        if least>most {return {},"dynamic input content is unsupported"}
    }
    reactive:=metalfx_responds("setReactiveMaskTextureEnabled:")
    if reactive {
        desc->setReactiveMaskTextureEnabled(true)
        desc->setReactiveMaskTextureFormat(.R8Unorm)
    }
    scaler:=desc->newTemporalScalerWithDevice(gpu)
    if scaler==nil {return {},fmt.tprintf("the device makes no temporal scaler of %dx%d to %dx%d",frame.input.x,frame.input.y,frame.output.x,frame.output.y)}
    base:=(^MFX.TemporalScalerBase)(scaler)
    base->setDepthReversed(true)
    // Only Display and Taa have storage usage. The depth, motion and mask
    // attachments have no ShaderWrite bit.
    ATTACHMENT :: MTL.TextureUsage{.ShaderRead,.RenderTarget}
    HISTORY :: MTL.TextureUsage{.ShaderRead,.ShaderWrite,.RenderTarget}
    attachments:=base->depthTextureUsage()+base->motionTextureUsage()
    if reactive {attachments+=base->reactiveTextureUsage()}
    missing:=(attachments-ATTACHMENT)+((base->colorTextureUsage()+base->outputTextureUsage())-HISTORY)
    if missing!={} {
        metalfx_native_release(scaler)
        return {},fmt.tprintf("the scaler needs textures of usage %v",missing)
    }
    return {
        handle=scaler,input=frame.input,output=frame.output,content_min=frame.content_min,
        least=least,most=most,reactive=reactive,
    },""
}

// Records the scaler into the command buffer of the frame, no encoder open.
@(private)
metalfx_encode :: proc(scaler:Metalfx_Scaler,frame:Metalfx_Frame,command:rawptr,textures:Metalfx_Textures) {
    s:=(^MFX.TemporalScaler)(scaler.handle)
    b:=(^MFX.TemporalScalerBase)(scaler.handle)
    b->setColorTexture((^MTL.Texture)(textures.color))
    b->setDepthTexture((^MTL.Texture)(textures.depth))
    b->setMotionTexture((^MTL.Texture)(textures.motion))
    b->setOutputTexture((^MTL.Texture)(textures.output))
    if scaler.reactive {b->setReactiveMaskTexture((^MTL.Texture)(textures.reactive))}
    b->setInputContentWidth(NS.UInteger(frame.content.x))
    b->setInputContentHeight(NS.UInteger(frame.content.y))
    b->setMotionVectorScaleX(frame.motion_scale.x)
    b->setMotionVectorScaleY(frame.motion_scale.y)
    b->setJitterOffsetX(frame.jitter.x)
    b->setJitterOffsetY(frame.jitter.y)
    b->setReset(frame.reset)
    s->encodeToCommandBuffer((^MTL.CommandBuffer)(command))
}

@(private)
metalfx_native_release :: proc(handle:rawptr) {(^NS.Object)(handle)->release()}

// Whether the scaler of this system takes a message: those of later systems
// are asked first. Of the class: one of the class itself, a class method.
@(private="file")
metalfx_responds :: proc(selector:cstring,class_method:=false) -> bool {
    NAME :: "MTLFXTemporalScalerDescriptor"
    class:=objc.Class(objc.objc_getMetaClass(NAME)) if class_method else objc.objc_lookUpClass(NAME)
    return class!=nil && bool(objc.class_respondsToSelector(class,objc.sel_registerName(selector)))
}
