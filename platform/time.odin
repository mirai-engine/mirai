package platform

import sdl "vendor:sdl3"

// Monotonic clock in nanoseconds. Its origin is arbitrary: only differences mean anything.
clock_ns :: proc "contextless" () -> u64 {return sdl.GetTicksNS()}
clock_seconds :: proc "contextless" () -> f64 {return f64(sdl.GetTicksNS())/1e9}

// Waits with the precision of the clock: the system sleeps most of the time
// and the rest is spun, so the caller wakes up within microseconds of the end.
sleep_precise :: proc "contextless" (nanoseconds:u64) {
    if nanoseconds>0 {sdl.DelayPrecise(nanoseconds)}
}
// Gives the time back to the system: cheap, and late by up to a scheduler quantum.
sleep_coarse :: proc "contextless" (nanoseconds:u64) {
    if nanoseconds>0 {sdl.DelayNS(nanoseconds)}
}

// limit: frames per second, 0 for no limit. vsync: the swapchain waits for
// the display; the GPU backend applies it, the pacing only accounts for it.
// One or the other paces: a platform holds no limit under vsync
// (frame_pacing_settled), since one that does not divide the refresh rate
// shows its frames for uneven times.
Frame_Pacing :: struct {limit:u32,vsync:bool}
FRAME_PACING_DEFAULT :: Frame_Pacing{limit=60} // without a display to follow
@(private)
frame_pacing_settled :: proc "contextless" (pacing:Frame_Pacing) -> Frame_Pacing {return {vsync=true} if pacing.vsync else pacing}
FRAME_DT_MAX :: f32(0.1)
// A frame that shows nothing (minimized, hidden, not presented) still polls
// its events at this rate instead of spinning.
IDLE_FRAME_NS :: u64(1_000_000_000/30)

// Time a frame has to last. With vsync on a presented frame lasts one refresh
// period: the swapchain alone can let the loop go unevenly (through the
// compositor of Windows, frames in pairs 28 and 5 ms apart at 60 Hz), and
// the input and the motion of each frame would follow it.
pacing_budget_ns :: proc "contextless" (pacing:Frame_Pacing,presented:bool,refresh_hz:f32) -> u64 {
    budget:=u64(0)
    if pacing.limit>0 {budget=1_000_000_000/u64(pacing.limit)}
    if !presented {return max(budget,IDLE_FRAME_NS)}
    if pacing.vsync && refresh_hz>0 {return refresh_period_ns(refresh_hz)}
    return budget
}
refresh_period_ns :: proc "contextless" (refresh_hz:f32) -> u64 {return u64(1e9/f64(refresh_hz)+0.5)}
// When the frame that ends now should end. Frames are spaced from the end
// the previous one aimed at, so the error of a sleep does not accumulate; a
// frame that ran long owes nothing to the next ones.
pacing_target_ns :: proc "contextless" (previous_target,now,budget:u64) -> u64 {
    if budget==0 {return now}
    target:=previous_target+budget
    if target<now {return now}
    if target>now+budget {return now+budget}
    return target
}

// The time a frame stands for, from the clock time since the previous one.
// With vsync a presented frame reaches the screen on a vertical blank, so it
// stands for a whole number of refresh periods, at least one; the clock only
// says when the swapchain let the loop go, which jitters, and motion scaled
// by it would not be even on the screen. carry holds how far the clock is
// ahead of the periods given and pays for the next ones, so their sum keeps
// up with the clock; a frame that would leave it more than a period behind
// takes the clock time instead.
frame_dt_ns :: proc "contextless" (elapsed:u64,pacing:Frame_Pacing,presented:bool,refresh_hz:f32,carry:^i64) -> u64 {
    if !pacing.vsync || !presented || refresh_hz<=0 {
        carry^=0
        return elapsed
    }
    period:=i64(refresh_period_ns(refresh_hz))
    total:=i64(elapsed)+carry^
    snapped:=max(total/period,1)*period
    if total-snapped < -period {
        carry^=0
        return elapsed
    }
    carry^=total-snapped
    return u64(snapped)
}

@(private)
Frame_Clock :: struct {
    last:u64,        // start of the previous frame, live frames included
    pace_target:u64, // when the previous frame was meant to end
    shown:bool,      // the previous frame was presented on a visible window
    carry:i64,       // of frame_dt_ns
}

@(private)
frame_clock_dt :: proc(p:^Platform,now:u64,presented:bool) -> f32 {
    if p.fixed_dt>0 {return p.fixed_dt}
    elapsed:=frame_dt_ns(now-p.clock.last,p.pacing,presented,p.window.refresh_hz,&p.clock.carry)
    return min(f32(f64(elapsed)/1e9),FRAME_DT_MAX)
}

pacing :: proc(p:^Platform) -> Frame_Pacing {return p.pacing}
set_pacing :: proc(p:^Platform,pacing:Frame_Pacing) {p.pacing=frame_pacing_settled(pacing)}

// The rate a window without focus goes at, at most; 0: as with it. An
// application that does not need to run behind others (an editor out of
// Play) lowers what it costs.
set_background :: proc(p:^Platform,limit:u32) {p.background=limit}

// Time a frame has to last, from what it showed and whether its window has
// the focus (always, headless).
frame_budget_ns :: proc "contextless" (pacing:Frame_Pacing,background:u32,shown,focused:bool,refresh_hz:f32,images:u32) -> u64 {
    budget:=pacing_budget_ns(pacing,shown,refresh_hz)
    if shown && images>1 {budget*=u64(images)}
    if focused || background==0 {return budget}
    return max(budget,1_000_000_000/u64(background))
}

// Ends the frame: sleeps what is left of its budget. presented is false when
// nothing was drawn, so the loop idles instead of spinning. The first frame
// that presents puts the window on the screen. images: those the frame shows,
// two when it generated one: the limit and vsync count the images.
frame_end :: proc(p:^Platform,presented:=true,images:=u32(1),on_demand:=false) {
    if p.window.veil>0 {window_veil_frame(&p.window,presented)}
    shown,focused:=presented || p.headless && on_demand,true
    if !p.headless {
        w:=&p.input.frame.window
        shown=presented && w.visible && !w.minimized
        focused=w.focused
    }
    budget:=frame_budget_ns(p.pacing,p.background,shown,focused,p.window.refresh_hz,images)
    now:=clock_ns()
    target:=pacing_target_ns(p.clock.pace_target,now,budget)
    if target>now {
        if on_demand && !presented && !p.headless && focused {
            // Leave the event in SDL for the next frame_begin. An early
            // wake must not postpone the next presentation by the idle budget.
            _=sdl.WaitEventTimeout(nil,i32((target-now+999_999)/1_000_000))
            target=clock_ns()
        } else {sleep_precise(target-now)}
        p.stats.paced_ns+=target-now
    }
    p.clock.pace_target=target
    p.clock.shown=shown
}
