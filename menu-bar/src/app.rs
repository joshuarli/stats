//! The AppKit shell: status items, one popup panel, a timer and a painter for scenes.

use std::cell::RefCell;
use std::path::{Path, PathBuf};
use std::ptr::NonNull;
use std::sync::mpsc;

use block2::RcBlock;
use dispatch2::DispatchQueue;
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, Bool, ProtocolObject};
use objc2::{AnyThread, DefinedClass, MainThreadMarker, MainThreadOnly, Message, define_class, msg_send, sel};
use objc2_app_kit::*;
use objc2_foundation::{NSDictionary, NSNotification, NSObject, NSObjectProtocol, NSPoint, NSRect, NSSize, NSString, NSTimer};

use crate::host::SAMPLE_MS;
use crate::model::Model;
use crate::scene::{self, Action, Align, Color, Face, Frame, Hue, Scene, Shape};
use crate::{Fixture, Kind, Poll, now_ms, signal};

fn rect(frame: Frame) -> NSRect {
    NSRect::new(NSPoint::new(frame.x, frame.y), NSSize::new(frame.width, frame.height))
}

fn dark() -> bool {
    NSAppearance::currentDrawingAppearance().name().to_string().contains("Dark")
}

fn ns_color(Color(hue, alpha): Color) -> Retained<NSColor> {
    let color = match hue {
        Hue::Accent => NSColor::controlAccentColor(),
        Hue::Background if dark() => NSColor::blackColor(),
        Hue::Background => NSColor::whiteColor(),
        Hue::Blue => NSColor::systemBlueColor(),
        Hue::Gray => NSColor::lightGrayColor(),
        Hue::Green => NSColor::systemGreenColor(),
        Hue::Orange => NSColor::systemOrangeColor(),
        Hue::Pink => NSColor::systemPinkColor(),
        Hue::Red => NSColor::systemRedColor(),
        Hue::Secondary => NSColor::secondaryLabelColor(),
        Hue::Teal => NSColor::systemTealColor(),
        Hue::Tertiary => NSColor::tertiaryLabelColor(),
        Hue::Text => NSColor::labelColor(),
        Hue::Yellow => NSColor::systemYellowColor(),
    };
    if alpha < 1.0 { color.colorWithAlphaComponent(alpha) } else { color }
}

fn path(points: &[(f64, f64)]) -> Retained<NSBezierPath> {
    let path = NSBezierPath::bezierPath();
    for (index, (x, y)) in points.iter().enumerate() {
        let point = NSPoint::new(*x, *y);
        if index == 0 { path.moveToPoint(point) } else { path.lineToPoint(point) }
    }
    path
}

fn font(size: f64, face: Face) -> Retained<NSFont> {
    // SAFETY: these are constants that AppKit initializes at load.
    let (light, regular, medium, bold) = unsafe { (NSFontWeightLight, NSFontWeightRegular, NSFontWeightMedium, NSFontWeightSemibold) };
    match face {
        Face::Light => NSFont::systemFontOfSize_weight(size, light),
        Face::Regular => NSFont::systemFontOfSize_weight(size, regular),
        Face::Medium => NSFont::systemFontOfSize_weight(size, medium),
        Face::Bold => NSFont::systemFontOfSize_weight(size, bold),
        Face::Digits => NSFont::monospacedDigitSystemFontOfSize_weight(size, regular),
        Face::Mono => NSFont::monospacedSystemFontOfSize_weight(size, regular),
    }
}

fn paint_text(text: &str, frame: Frame, size: f64, face: Face, align: Align, color: Color) {
    let style = NSMutableParagraphStyle::new();
    style.setLineBreakMode(NSLineBreakMode::ByTruncatingTail);
    style.setAlignment(match align {
        Align::Left => NSTextAlignment::Left,
        Align::Center => NSTextAlignment::Center,
        Align::Right => NSTextAlignment::Right,
    });
    let (font, color) = (font(size, face), ns_color(color));
    // SAFETY: these are constants that AppKit initializes at load.
    let keys = unsafe { [NSFontAttributeName, NSForegroundColorAttributeName, NSParagraphStyleAttributeName] };
    let values: [&AnyObject; 3] = [&font, &color, &style];
    let attributes = NSDictionary::from_slices(&keys, &values);
    // SAFETY: each value has the type that its key requires.
    unsafe { NSString::from_str(text).drawInRect_withAttributes(rect(frame), Some(&attributes)) };
}

fn paint(shape: &Shape) {
    match shape {
        Shape::Box { frame, radius, color } => {
            ns_color(*color).setFill();
            NSBezierPath::bezierPathWithRoundedRect_xRadius_yRadius(rect(*frame), *radius, *radius).fill();
        }
        Shape::Line { points, width, round, color } => {
            let path = path(points);
            path.setLineWidth(*width);
            if *round {
                path.setLineCapStyle(NSLineCapStyle::Round);
            }
            ns_color(*color).setStroke();
            path.stroke();
        }
        Shape::Area { points, top, bottom } => {
            let path = path(points);
            path.closePath();
            if top == bottom {
                ns_color(*top).setFill();
                path.fill();
            } else if let Some(gradient) = NSGradient::initWithStartingColor_endingColor(NSGradient::alloc(), &ns_color(*top), &ns_color(*bottom)) {
                gradient.drawInBezierPath_angle(&path, 90.0);
            }
        }
        Shape::Text { text, frame, size, face, align, color } => paint_text(text, *frame, *size, *face, *align, *color),
        Shape::Symbol { name, frame } => {
            if let Some(image) = NSImage::imageWithSystemSymbolName_accessibilityDescription(&NSString::from_str(name), None) {
                let size = image.size();
                let scale = (frame.width / size.width).min(frame.height / size.height);
                let (width, height) = (size.width * scale, size.height * scale);
                let area = Frame { x: frame.x + (frame.width - width) / 2.0, y: frame.y + (frame.height - height) / 2.0, width, height };
                // SAFETY: no hints are passed.
                unsafe { image.drawInRect_fromRect_operation_fraction_respectFlipped_hints(rect(area), NSRect::ZERO, NSCompositingOperation::SourceOver, 0.5, true, None) };
            }
        }
    }
}

struct CanvasState {
    scene: RefCell<Scene>,
    pressed: RefCell<Option<Action>>,
    /// The popup takes clicks; a status item leaves them to its button.
    interactive: bool,
}

define_class!(
    // SAFETY: NSView allows subclassing, and Canvas does not implement Drop.
    #[unsafe(super(NSView))]
    #[thread_kind = MainThreadOnly]
    #[ivars = CanvasState]
    struct Canvas;

    impl Canvas {
        #[unsafe(method(isFlipped))]
        fn is_flipped(&self) -> bool {
            true
        }

        #[unsafe(method(drawRect:))]
        fn draw_rect(&self, _dirty: NSRect) {
            self.paint();
        }

        /// AppKit draws a layer of this size on the GPU, which reserves about 185 MB. Giving the
        /// layer an image instead keeps the drawing on the CPU.
        #[unsafe(method(wantsUpdateLayer))]
        fn wants_update_layer(&self) -> bool {
            true
        }

        #[unsafe(method(updateLayer))]
        fn update_layer(&self) {
            let view = self.retain();
            // The image may be drawn after this method, when the appearance is no longer set.
            let handler = RcBlock::new(move |_: NSRect| {
                let painted = view.clone();
                view.effectiveAppearance().performAsCurrentDrawingAppearance(&RcBlock::new(move || painted.paint()));
                Bool::YES
            });
            let image = NSImage::imageWithSize_flipped_drawingHandler(self.bounds().size, true, &handler);
            let scale = self.window().map_or(2.0, |window| window.backingScaleFactor());
            // SAFETY: a layer takes the contents that an image makes for it.
            unsafe {
                let contents: Retained<AnyObject> = msg_send![&image, layerContentsForContentsScale: scale];
                let layer: Option<Retained<AnyObject>> = msg_send![self, layer];
                if let Some(layer) = layer {
                    let _: () = msg_send![&layer, setContents: &*contents];
                }
            }
        }

        #[unsafe(method_id(hitTest:))]
        fn hit_test(&self, point: NSPoint) -> Option<Retained<NSView>> {
            // SAFETY: the superclass implements this method with this signature.
            if self.ivars().interactive { unsafe { msg_send![super(self), hitTest: point] } } else { None }
        }

        #[unsafe(method(acceptsFirstMouse:))]
        fn accepts_first_mouse(&self, _event: Option<&NSEvent>) -> bool {
            true
        }

        #[unsafe(method(mouseDown:))]
        fn mouse_down(&self, event: &NSEvent) {
            let action = self.ivars().scene.borrow().action(self.position(event)).cloned();
            self.ivars().pressed.replace(action);
        }

        #[unsafe(method(mouseUp:))]
        fn mouse_up(&self, event: &NSEvent) {
            let pressed = self.ivars().pressed.take();
            let action = self.ivars().scene.borrow().clicked(pressed, self.position(event), event.clickCount());
            if let Some(action) = action {
                with_app(|app| app.act(action));
            }
        }

        #[unsafe(method(mouseMoved:))]
        fn mouse_moved(&self, event: &NSEvent) {
            let cursor = Some(self.position(event));
            with_app(|app| app.hover(cursor));
        }

        #[unsafe(method(mouseExited:))]
        fn mouse_exited(&self, _event: &NSEvent) {
            with_app(|app| app.hover(None));
        }
    }
);

impl Canvas {
    fn new(mtm: MainThreadMarker, interactive: bool) -> Retained<Self> {
        let this = Self::alloc(mtm).set_ivars(CanvasState { scene: RefCell::default(), pressed: RefCell::default(), interactive });
        // SAFETY: init takes no arguments.
        let this: Retained<Self> = unsafe { msg_send![super(this), init] };
        if interactive {
            let options = NSTrackingAreaOptions::ActiveAlways | NSTrackingAreaOptions::MouseEnteredAndExited | NSTrackingAreaOptions::MouseMoved | NSTrackingAreaOptions::InVisibleRect;
            // SAFETY: the owner is the view that holds the area, so it outlives it.
            let area = unsafe { NSTrackingArea::initWithRect_options_owner_userInfo(NSTrackingArea::alloc(), NSRect::ZERO, options, Some(&this), None) };
            this.addTrackingArea(&area);
            this.setAccessibilityElement(true);
        }
        this
    }

    fn paint(&self) {
        if self.ivars().interactive {
            ns_color(Hue::Background.into()).setFill();
            NSBezierPath::fillRect(self.bounds());
        }
        self.ivars().scene.borrow().shapes.iter().for_each(paint);
    }

    fn position(&self, event: &NSEvent) -> (f64, f64) {
        let point = self.convertPoint_fromView(event.locationInWindow(), None);
        (point.x, point.y)
    }

    fn show(&self, scene: Scene) {
        if *self.ivars().scene.borrow() != scene {
            if self.ivars().interactive {
                let summary = NSString::from_str(&scene.spoken());
                self.setAccessibilityLabel(Some(&summary));
                if let Some(window) = self.window() {
                    window.setAccessibilityLabel(Some(&summary));
                }
            }
            self.ivars().scene.replace(scene);
            self.setNeedsDisplay(true);
        }
    }
}

define_class!(
    // SAFETY: NSObject has no subclassing requirements, and Delegate does not implement Drop.
    #[unsafe(super(NSObject))]
    #[thread_kind = MainThreadOnly]
    struct Delegate;

    unsafe impl NSObjectProtocol for Delegate {}

    unsafe impl NSApplicationDelegate for Delegate {
        #[unsafe(method(applicationDidFinishLaunching:))]
        fn did_finish_launching(&self, _notification: &NSNotification) {
            with_app(|app| {
                app.items = status_items(self);
                app.render();
                app.refresh();
            });
        }
    }

    impl Delegate {
        #[unsafe(method(tick:))]
        fn tick(&self, _timer: &NSTimer) {
            with_app(App::tick);
        }

        #[unsafe(method(systemDidWake:))]
        fn system_did_wake(&self, _notification: &NSNotification) {
            with_app(App::refresh);
        }

        #[unsafe(method(itemClicked:))]
        fn item_clicked(&self, sender: &NSStatusBarButton) {
            let kind = usize::try_from(sender.tag()).ok().and_then(|index| Kind::ALL.get(index)).copied();
            if let Some(kind) = kind {
                with_app(|app| app.item_clicked(kind, sender));
            }
        }
    }
);

impl Delegate {
    fn new(mtm: MainThreadMarker) -> Retained<Self> {
        let this = Self::alloc(mtm).set_ivars(());
        // SAFETY: init takes no arguments.
        unsafe { msg_send![super(this), init] }
    }
}

struct App {
    model: Model,
    items: Vec<(Kind, Retained<NSStatusItem>, Retained<Canvas>)>,
    panel: Retained<NSPanel>,
    canvas: Retained<Canvas>,
    open: Option<Kind>,
    cursor: Option<(f64, f64)>,
    /// Whether to ask for processes too. The worker answers each request once.
    requests: mpsc::Sender<bool>,
    in_flight: bool,
    /// The request in flight did not ask for what the popup now needs.
    pending: bool,
    /// The reply in flight describes the time before a pause or a resume.
    discard: bool,
}

thread_local! {
    static APP: RefCell<Option<App>> = const { RefCell::new(None) };
}

fn with_app(change: impl FnOnce(&mut App)) {
    APP.with_borrow_mut(|app| app.as_mut().map(change));
}

impl App {
    fn tick(&mut self) {
        if self.in_flight {
            self.render();
        }
        self.refresh();
    }

    /// Keeps one request in flight; a call that finds one asks nothing.
    fn refresh(&mut self) {
        if !self.model.paused && !self.in_flight {
            self.in_flight = self.requests.send(matches!(self.open, Some(Kind::Cpu | Kind::Ram))).is_ok();
        }
    }

    fn receive(&mut self, poll: Result<Poll, String>) {
        self.in_flight = false;
        if !std::mem::take(&mut self.discard) {
            self.model.apply(poll, now_ms());
            self.render();
        }
        if std::mem::take(&mut self.pending) {
            self.refresh();
        }
    }

    fn render(&mut self) {
        let now = now_ms();
        self.model.expire(now);
        for (kind, _, canvas) in &self.items {
            canvas.show(scene::item(*kind, &self.model, canvas.frame().size.height));
        }
        if let Some(kind) = self.open {
            self.canvas.show(scene::popup(kind, &self.model, self.cursor, now));
        }
    }

    fn hover(&mut self, cursor: Option<(f64, f64)>) {
        self.cursor = cursor;
        self.render();
    }

    fn act(&mut self, action: Action) {
        let model = &mut self.model;
        match action {
            Action::Quit => std::process::exit(0),
            Action::TogglePause => {
                model.set_paused(!model.paused);
                self.discard = self.in_flight;
                self.pending = self.in_flight;
                self.refresh();
            }
            Action::ToggleGrouping => model.toggle_grouping(),
            Action::ToggleOwner(owner) => model.owner = Some(owner).filter(|owner| model.owner.as_ref() != Some(owner)),
            Action::ToggleProcess(key) => {
                model.selected = Some(key).filter(|_| model.selected != Some(key));
                model.signal_result = None;
            }
            Action::Send(key, signal) => {
                model.selected = None;
                model.signal_result = Some(match signal::send(key, signal) {
                    Ok(()) => format!("Sent {} to process {}", signal.name(), key.pid),
                    Err(reason) => format!("Did not signal process {}: {reason}", key.pid),
                });
                self.pending = self.in_flight;
                self.refresh();
            }
            Action::Copy(text) => {
                let pasteboard = NSPasteboard::generalPasteboard();
                pasteboard.clearContents();
                // SAFETY: this is a constant that AppKit initializes at load.
                pasteboard.setString_forType(&NSString::from_str(&text), unsafe { NSPasteboardTypeString });
            }
        }
        self.render();
    }

    fn close(&mut self) {
        if self.open.take().is_some() {
            self.panel.orderOut(None);
        }
        self.cursor = None;
        self.model.selected = None;
        self.model.signal_result = None;
    }

    fn item_clicked(&mut self, kind: Kind, button: &NSStatusBarButton) {
        let was_open = self.open == Some(kind);
        self.close();
        let Some(window) = button.window().filter(|_| !was_open) else { return };
        let Some(screen) = window.screen().or_else(|| NSScreen::mainScreen(window.mtm())) else { return };
        let screen = screen.visibleFrame();
        let now = now_ms();
        self.model.expire(now);
        let scene = scene::popup(kind, &self.model, None, now);
        let size = NSSize::new(scene.width, scene.height);
        let anchor = window.convertRectToScreen(button.frame());
        let x = anchor.origin.x.min(screen.origin.x + screen.size.width - size.width);
        // A popup taller than the screen loses its end, not the buttons at its top.
        let y = (anchor.origin.y - size.height - 2.0).max(screen.origin.y).min(screen.origin.y + screen.size.height - size.height);
        let frame = NSRect::new(NSPoint::new(x, y), size);
        if self.panel.frame() != frame {
            self.panel.setFrame_display(frame, false);
        }
        self.open = Some(kind);
        self.canvas.show(scene);
        self.panel.makeKeyAndOrderFront(None);
        self.pending = self.in_flight;
        self.refresh();
    }
}

define_class!(
    // SAFETY: NSPanel allows subclassing, and Popup does not implement Drop.
    #[unsafe(super(NSPanel))]
    #[thread_kind = MainThreadOnly]
    struct Popup;

    impl Popup {
        /// A borderless panel gets no mouse-moved events unless it can become key.
        #[unsafe(method(canBecomeKeyWindow))]
        fn can_become_key(&self) -> bool {
            true
        }
    }
);

fn make_panel(mtm: MainThreadMarker, canvas: &Canvas) -> Retained<NSPanel> {
    let style = NSWindowStyleMask::Borderless | NSWindowStyleMask::NonactivatingPanel;
    let panel = Popup::alloc(mtm).set_ivars(());
    // SAFETY: this is NSWindow's designated initializer with its documented argument types.
    let panel: Retained<Popup> = unsafe { msg_send![super(panel), initWithContentRect: NSRect::ZERO, styleMask: style, backing: NSBackingStoreType::Buffered, defer: true] };
    // SAFETY: the panel is held by a Retained, so AppKit must not release it on close.
    unsafe { panel.setReleasedWhenClosed(false) };
    panel.setFloatingPanel(true);
    panel.setAnimationBehavior(NSWindowAnimationBehavior::None);
    panel.setLevel(NSStatusWindowLevel);
    panel.setOpaque(false);
    panel.setBackgroundColor(Some(&NSColor::clearColor()));
    panel.setHasShadow(true);

    let backdrop = NSView::new(mtm);
    backdrop.setWantsLayer(true);
    // SAFETY: a layer-backed view has a CALayer, which has these properties.
    unsafe {
        let layer: Option<Retained<AnyObject>> = msg_send![&backdrop, layer];
        if let Some(layer) = layer {
            let _: () = msg_send![&layer, setCornerRadius: 6.0f64];
            let _: () = msg_send![&layer, setMasksToBounds: true];
        }
    }
    canvas.setAutoresizingMask(NSAutoresizingMaskOptions::ViewWidthSizable | NSAutoresizingMaskOptions::ViewHeightSizable);
    backdrop.addSubview(canvas);
    panel.setContentView(Some(&backdrop));
    panel.into_super()
}

fn status_items(delegate: &Delegate) -> Vec<(Kind, Retained<NSStatusItem>, Retained<Canvas>)> {
    let mtm = delegate.mtm();
    let bar = NSStatusBar::systemStatusBar();
    let mut items = Vec::new();
    for (index, kind) in Kind::ALL.into_iter().enumerate() {
        let item = bar.statusItemWithLength(scene::item_width(kind));
        let Some(button) = item.button(mtm) else { continue };
        let canvas = Canvas::new(mtm, false);
        canvas.setFrame(NSRect::new(NSPoint::ZERO, NSSize::new(scene::item_width(kind), bar.thickness())));
        button.addSubview(&canvas);
        button.setTag(index as isize);
        // SAFETY: the delegate implements the selector and lives as long as the application.
        unsafe {
            button.setTarget(Some(delegate));
            button.setAction(Some(sel!(itemClicked:)));
        }
        button.setAccessibilityLabel(Some(&NSString::from_str(&kind.name().to_uppercase())));
        items.push((kind, item, canvas));
    }
    items
}

/// Shows the menu bar items until the user quits.
pub fn run(socket: Option<PathBuf>) {
    let mtm = MainThreadMarker::new().expect("main runs on the main thread");
    let application = NSApplication::sharedApplication(mtm);
    application.setActivationPolicy(NSApplicationActivationPolicy::Accessory);
    let delegate = Delegate::new(mtm);
    let (requests, work) = mpsc::channel();
    std::thread::spawn(move || {
        for with_processes in work {
            let poll = Poll::fetch(socket.as_deref(), with_processes);
            DispatchQueue::main().exec_async(move || with_app(|app| app.receive(poll)));
        }
    });

    let canvas = Canvas::new(mtm, true);
    let panel = make_panel(mtm, &canvas);
    let app = App { model: Model::default(), items: Vec::new(), panel, canvas, open: None, cursor: None, requests, in_flight: false, pending: false, discard: false };
    APP.set(Some(app));

    let outside = RcBlock::new(|_event: NonNull<NSEvent>| with_app(App::close));
    let clicks = NSEventMask::LeftMouseDown | NSEventMask::RightMouseDown;
    let _monitor = NSEvent::addGlobalMonitorForEventsMatchingMask_handler(clicks, &outside);
    // SAFETY: the delegate implements both selectors and lives as long as the application.
    let _timer = unsafe {
        NSWorkspace::sharedWorkspace().notificationCenter().addObserver_selector_name_object(&delegate, sel!(systemDidWake:), Some(NSWorkspaceDidWakeNotification), None);
        NSTimer::scheduledTimerWithTimeInterval_target_selector_userInfo_repeats(SAMPLE_MS as f64 / 1_000.0, &delegate, sel!(tick:), None, true)
    };
    application.setDelegate(Some(ProtocolObject::from_ref(&*delegate)));
    application.run();
}

/// Renders one popup, or the menu bar items when `kind` is None, from recorded replies.
pub fn capture(fixture: Fixture, kind: Option<Kind>, output: &Path) -> Result<(), String> {
    let mtm = MainThreadMarker::new().expect("main runs on the main thread");
    NSApplication::sharedApplication(mtm);
    let (now, count) = (now_ms(), fixture.hosts.len() as u64);
    let mut model = Model::default();
    for (index, host) in fixture.hosts.into_iter().enumerate() {
        let asked_ms = now - (count - 1 - index as u64) * SAMPLE_MS;
        let poll = Poll { asked_ms, status: fixture.status.clone(), processes: fixture.processes.clone(), host: Some(host) };
        model.apply(Ok(poll), asked_ms);
    }
    let scenes = match kind {
        Some(kind) => vec![scene::popup(kind, &model, None, now)],
        None => Kind::ALL.map(|kind| scene::item(kind, &model, NSStatusBar::systemStatusBar().thickness())).into(),
    };
    let views = NSView::new(mtm);
    let mut size = NSSize::new(0.0, 0.0);
    for scene in scenes {
        let canvas = Canvas::new(mtm, true);
        canvas.setFrame(NSRect::new(NSPoint::new(size.width, 0.0), NSSize::new(scene.width, scene.height)));
        (size.width, size.height) = (size.width + scene.width, scene.height);
        canvas.show(scene);
        views.addSubview(&canvas);
    }
    views.setFrameSize(size);
    let bitmap = views.bitmapImageRepForCachingDisplayInRect(views.bounds()).ok_or("cannot create a bitmap")?;
    views.cacheDisplayInRect_toBitmapImageRep(views.bounds(), &bitmap);
    // SAFETY: no properties are passed.
    let png = unsafe { bitmap.representationUsingType_properties(NSBitmapImageFileType::PNG, &NSDictionary::new()) }.ok_or("cannot encode a PNG")?;
    std::fs::write(output, png.to_vec()).map_err(|error| format!("{}: {error}", output.display()))
}
