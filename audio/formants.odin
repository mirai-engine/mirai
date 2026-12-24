package mirai_audio

import "core:math"
import mm "mirai:std/math"

// The formants of a voice moved as a vocal tract filled with another gas moves them: by k = c / c_air, the speed of
// sound in what fills it over that in the air it was recorded in, as the resonances of a tract of length l fall
// c/2l apart (Fant 1970, Acoustic Theory of Speech Production, p. 61); its pitch, which the vocal folds make,
// stays. Each formant moves by its own: the walls of the tract are a mass that shunts the inertance of the air in it
// (Fant 1970, p. 131: they raise F1 of an [i] of 300 Hz by sqrt(1 + 0.25)), a resonance F_w = 150 Hz of the walls
// with the cavity that adds to each formant of the hard tube as F^2 = F_hard^2 + F_w^2. The gas moves the tube's
// formants by k and leaves F_w as it is (the stiffness of a gas, gamma p, changes little from one to another at
// the same pressure), so a formant of the air at F goes to sqrt(k^2 (F^2 - F_w^2) + F_w^2): F1 less than k, the high
// ones nearly by k. A liquid is out of the model; it is moved as a gas would be. Each frame of FORMANT_FRAME samples, FORMANT_HOP apart under the square root of a
// Hann window (weighted overlap-add: Allen 1977; Crochiere 1980), has the envelope of its spectrum up to
// FORMANT_BAND fitted by selective linear prediction (Makhoul 1975, III-C, with III-D eq. 69: the model fitted to
// that part of the spectrum alone, mapped onto 0 to pi, its autocorrelation from the power of each bin there;
// preemphasis, eqs. 87 and 88; Durbin's recursion, eqs. 38a-e; the model spectrum G^2 / |A|^2).
// Each bin f is multiplied by the envelope at g over that at f, g the frequency that goes to f: the envelope that was
// at g moves to f, the gain G cancelling. Above the band the envelope is that of its edge: in a lighter gas (k over 1) the bins from the band
// up to k times it take the envelope moved from under the band over that edge's, and the rest stays. Added back under the same window, the frames give the voice back
// FORMANT_FRAME samples later: unchanged, within rounding, when k is 1.

FORMANT_FRAME :: 1024 // samples of a frame: 21 ms at 48 kHz, five periods of a voice of 240 Hz
FORMANT_HOP :: FORMANT_FRAME/4
// Hz of the spectrum the envelope is fitted to: the five formants of every vowel of Fant's table 2.31-1 (p. 109)
// lie under 4.7 kHz.
FORMANT_BAND :: 6000
// Poles of the envelope over that band: about 2.7 a kHz, as Makhoul fits 28 to the 10 kHz of speech sampled at
// 20 kHz (his fig. 3); 8 resonances, far fewer than the 50 harmonics of a voice of 120 Hz there, so it follows the
// formants and not the harmonics.
FORMANT_ORDER :: 16
// Voices whose formants move at once; one more plays as recorded.
FORMANT_SLOTS :: 8
// The share of the power of a frame added to the diagonal of its autocorrelation, as white noise 60 dB under it:
// the remedy Makhoul gives for an ill-conditioned matrix (p. 574), that of a spectrum whose range in the band is
// wide, as the fall of a dark voice toward its highs. The model follows the envelope down to 60 dB under its peak.
FORMANT_FLOOR :: 1e-6
// Hz: the resonance of the walls of the tract with its cavity, F_w (Fant 1970, p. 131).
FORMANT_WALL :: 150
FORMANT_SCALE_MIN :: f32(0.25)

// How the formants of a voice move in another gas: Wall, as Fant's tract whose walls resonate with its cavity at
// FORMANT_WALL, the first formant held up; Scaled, each by the scale alone, as a rigid tract would; Off, not at all:
// the voices play as recorded and take no slot. Wall and Scaled cost the same.
Formant_Form :: enum u8 {Wall,Scaled,Off}

FORMANT_SCALE_MAX :: f32(4)

// The frames of a voice whose formants move, per channel: the last FORMANT_FRAME samples in, and what is still to
// come out of the frames added so far. The sample at `at` is the oldest in and the next out.
@(private)
Formant_Shift :: struct {
    used:bool,
    input,output:[2][FORMANT_FRAME]f32,
    at,since:int,
}

// Moves the formants of a voice by scale, the speed of sound in its vocal tract over that in the air it was
// recorded in, from the next chunk: below 1 lower, as in SF6 or CO2, above 1 higher, as in helium. Only a voice
// that started with Voice_Desc.formants above 0 has its formants moved; it took a slot then. False for a scale
// that is not a number or not above 0, or an ended voice.
voice_set_formants :: proc(m:^Mixer,voice:Voice,scale:f32) -> bool {
    if !(scale>0) || !finite(scale) {return false}
    return voice_send(m,voice,{kind=.Voice_Formants,value=clamp(scale,FORMANT_SCALE_MIN,FORMANT_SCALE_MAX)})
}

@(private)
formants_init :: proc(m:^Mixer) -> Error {
    failed:=mm.fft_init(&m.formant_fft,FORMANT_FRAME,m.allocator)
    if failed!=nil {return .Out_Of_Memory}
    band:=min(int(f64(FORMANT_BAND)*FORMANT_FRAME/f64(m.sample_rate)+0.5),FORMANT_FRAME/2)
    m.formant_band=band
    if m.formant_window,failed=make([]f32,FORMANT_FRAME,m.allocator);failed!=nil {return .Out_Of_Memory}
    if m.formant_slots,failed=make([]Formant_Shift,FORMANT_SLOTS,m.allocator);failed!=nil {return .Out_Of_Memory}
    if m.formant_scratch,failed=make([]f32,2*FORMANT_FRAME+2,m.allocator);failed!=nil {return .Out_Of_Memory}
    // cos and sin of i w_m, w_m = pi m / band, for the lags i to FORMANT_ORDER + 1 and the bins m of the band.
    if m.formant_cos,failed=make([]f64,(FORMANT_ORDER+2)*(band+1),m.allocator);failed!=nil {return .Out_Of_Memory}
    if m.formant_sin,failed=make([]f64,(FORMANT_ORDER+2)*(band+1),m.allocator);failed!=nil {return .Out_Of_Memory}
    for i in 0..=FORMANT_ORDER+1 {
        for b in 0..=band {
            angle:=math.PI*f64(i*b)/f64(band)
            m.formant_cos[i*(band+1)+b],m.formant_sin[i*(band+1)+b]=math.cos(angle),math.sin(angle)
        }
    }
    // Periodic: its windows a quarter apart add up to 2 (the square of this one is the Hann window).
    for &w,j in m.formant_window {w=f32(math.sqrt(0.5-0.5*math.cos(2*math.PI*f64(j)/FORMANT_FRAME)))}
    return .None
}

@(private)
formants_destroy :: proc(m:^Mixer) {
    mm.fft_destroy(&m.formant_fft,m.allocator)
    delete(m.formant_window,m.allocator);delete(m.formant_slots,m.allocator);delete(m.formant_scratch,m.allocator)
    delete(m.formant_cos,m.allocator);delete(m.formant_sin,m.allocator)
}

// Whether a voice moves its formants: one that asks takes a free slot on its first chunk, and plays as recorded
// when there is none.
@(private)
formant_take :: proc "contextless" (m:^Mixer,v:^Mix_Voice) -> bool {
    if v.formant_slot>0 {return true}
    if !(v.formants>0) || v.formant_tried {return false}
    v.formant_tried=true
    for &slot,i in m.formant_slots {
        if slot.used {continue}
        slot.used=true
        slot.at,slot.since=0,0
        slot.input,slot.output={},{}
        v.formant_slot=u8(i+1)
        return true
    }
    return false
}

// The frequency of the air whose formant a tract of scale k moves to f, Hz: the inverse of
// sqrt(k^2 (g^2 - F_w^2) + F_w^2), 0 below where it reaches; w the wall's F_w, 0 for a rigid tract.
formant_source :: proc "contextless" (f,k:f64,w:=f64(FORMANT_WALL)) -> f64 {
    return math.sqrt(max(w*w+(f*f-w*w)/(k*k),0))
}

// Where a tract of scale k moves a formant of the air at f, Hz.
formant_moved :: proc "contextless" (f,k:f64,w:=f64(FORMANT_WALL)) -> f64 {
    return math.sqrt(max(k*k*(f*f-w*w)+w*w,0))
}

@(private)
formant_release :: proc "contextless" (m:^Mixer,v:^Mix_Voice) {
    if v.formant_slot>0 {m.formant_slots[v.formant_slot-1].used=false}
    v.formant_slot=0
}

// Frames [from,to) of stereo out, a voice at unity, come out of its frames FORMANT_FRAME samples later.
@(private)
formant_run :: proc "contextless" (m:^Mixer,v:^Mix_Voice,out:[^]f32,from,to:int) #no_bounds_check {
    f:=&m.formant_slots[v.formant_slot-1]
    channels:=int(v.source.channels)
    k:=clamp(v.formants,FORMANT_SCALE_MIN,FORMANT_SCALE_MAX)
    for i in from..<to {
        for c in 0..<channels {
            f.input[c][f.at]=out[i*2+c]
            out[i*2+c]=f.output[c][f.at]
            f.output[c][f.at]=0
        }
        f.at=(f.at+1)&(FORMANT_FRAME-1)
        f.since+=1
        if f.since==FORMANT_HOP {
            f.since=0
            for c in 0..<channels {formant_frame(m,f,c,k)}
        }
    }
}

// One frame of channel c: its formants moved by k, added to what comes out.
@(private)
formant_frame :: proc "contextless" (m:^Mixer,f:^Formant_Shift,c:int,k:f32) #no_bounds_check {
    N :: FORMANT_FRAME
    P :: FORMANT_ORDER
    band:=m.formant_band
    s:=m.formant_scratch
    frame,spectrum:=s[:N],s[N:][:N+2]
    // In f64: the power of a band spans 100 dB and more.
    power,inverse:[N/2+1]f64
    w:=m.formant_window
    input:=&f.input[c]
    for j in 0..<N {frame[j]=input[(f.at+j)&(N-1)]*w[j]}
    mm.fft_forward(&m.formant_fft,frame,spectrum)
    if k!=1 {
        // The autocorrelation of the band (eq. 69), the trapezoid over its bins 0 to band onto 0 to pi.
        for b in 0..=band {power[b]=f64(spectrum[2*b])*f64(spectrum[2*b])+f64(spectrum[2*b+1])*f64(spectrum[2*b+1])}
        power[0]*=0.5
        power[band]*=0.5
        lags:[P+2]f64
        for i in 0..=P+1 {
            row:=m.formant_cos[i*(band+1):]
            sum:f64
            for b in 0..=band {sum+=power[b]*row[b]}
            lags[i]=sum
        }
        if lags[0]>1e-20 {
            // Preemphasis (eqs. 87, 88): through 1 + lead z^-1, lead = -R(1)/R(0), the predictor of first order, the
            // fall of a voice toward its highs flattens and the model follows its high formants as its low ones. Its
            // autocorrelation is (1 + lead^2) R(i) + lead (R(i-1) + R(i+1)).
            lead:=-lags[1]/lags[0]
            r:[P+1]f64
            for i in 0..=P {r[i]=(1+lead*lead)*lags[i]+lead*(lags[abs(i-1)]+lags[i+1])}
            // The predictor of order P (eqs. 38a-e).
            a:[P+1]f64
            before:[P+1]f64
            a[0]=1
            e:=r[0]*(1+FORMANT_FLOOR)
            for i in 1..=P {
                acc:=r[i]
                for j in 1..<i {acc+=a[j]*r[i-j]}
                reflection:=-acc/e
                before=a
                for j in 1..<i {a[j]=before[j]+reflection*before[i-j]}
                a[i]=reflection
                e*=1-reflection*reflection
                if !(e>0) {break}
            }
            // The inverse of the envelope at each bin of the band: |A(e^jw)| times the gain of the preemphasis
            // there, |1 + lead e^-jw|, which the spectrum itself does not have.
            for b in 0..=band {
                re,im:=f64(0),f64(0)
                for x,j in a {
                    re+=x*m.formant_cos[j*(band+1)+b]
                    im-=x*m.formant_sin[j*(band+1)+b]
                }
                emphasis:=1+lead*lead+2*lead*m.formant_cos[band+1+b]
                inverse[b]=math.sqrt((re*re+im*im)*max(emphasis,0))
            }
            // Each bin under the band takes the envelope from where it moves from (formant_source); past it, the
            // gain where the model ends.
            hz:=f64(m.sample_rate)/N
            wall:=0.0 if m.formant_form_now==.Scaled else f64(FORMANT_WALL)
            for b in 0..=N/2 {
                here:=min(b,band)
                at:=min(formant_source(f64(b)*hz,f64(k),wall)/hz,f64(band))
                low:=min(int(at),band-1)
                t:=at-f64(low)
                moved:=inverse[low]+(inverse[low+1]-inverse[low])*t
                gain:=f32(inverse[here]/max(moved,1e-300))
                spectrum[2*b]*=gain
                spectrum[2*b+1]*=gain
            }
        }
    }
    mm.fft_inverse(&m.formant_fft,spectrum,frame)
    output:=&f.output[c]
    for j in 0..<N {output[(f.at+j)&(N-1)]+=frame[j]*w[j]*0.5}
}

// How the voices of the mixer's user move their formants (Formant_Form): Wall and Scaled from the next frame; Off is
// for its user to read, which then starts its voices as recorded. False for one that is none of them, or a full queue.
mixer_set_formant_form :: proc(m:^Mixer,form:Formant_Form) -> bool {
    if form>max(Formant_Form) {return false}
    if form==m.formant_form {return true}
    if !command_push(m,{kind=.Formant_Form,index=u32(form)}) {return false}
    m.formant_form=form
    return true
}

mixer_formant_form :: proc(m:^Mixer) -> Formant_Form {return m.formant_form}
