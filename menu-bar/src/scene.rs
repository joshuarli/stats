//! Lays out each view as shapes and click targets. The proportions follow joshuarli/mactop bd02244.
//!
//! Coordinates are points from the top left, and y grows downwards.

use std::collections::VecDeque;
use std::f64::consts::{FRAC_PI_2, PI};

use stats::awareness::model::{ProcessKey, ProcessView, Severity};

use crate::host::{Point, SAMPLE_MS, Series, WINDOW_MS};
use crate::model::{Grouping, Model, memory, ownership};
use crate::signal::Signal;
use crate::{Kind, format};

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Hue {
    Accent,
    Background,
    Blue,
    Gray,
    Green,
    Orange,
    Pink,
    Red,
    Secondary,
    Teal,
    Tertiary,
    Text,
    Yellow,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Color(pub Hue, pub f64);

impl From<Hue> for Color {
    fn from(hue: Hue) -> Self {
        Self(hue, 1.0)
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Frame {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Frame {
    fn contains(&self, (x, y): (f64, f64)) -> bool {
        x >= self.x && x < self.x + self.width && y >= self.y && y < self.y + self.height
    }
}

fn frame(x: f64, y: f64, width: f64, height: f64) -> Frame {
    Frame { x, y, width, height }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Align {
    Left,
    Center,
    Right,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Face {
    Light,
    Regular,
    Medium,
    Bold,
    Digits,
    Mono,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Shape {
    Box { frame: Frame, radius: f64, color: Color },
    Line { points: Vec<(f64, f64)>, width: f64, round: bool, color: Color },
    /// Filled from `top` to `bottom`.
    Area { points: Vec<(f64, f64)>, top: Color, bottom: Color },
    Text { text: String, frame: Frame, size: f64, face: Face, align: Align, color: Color },
    Symbol { name: &'static str, frame: Frame },
}

#[derive(Debug, Clone, PartialEq)]
pub enum Action {
    Quit,
    TogglePause,
    ToggleGrouping,
    ToggleOwner(String),
    ToggleProcess(ProcessKey),
    Send(ProcessKey, Signal),
    Copy(String),
}

#[derive(Debug, Default, PartialEq)]
pub struct Scene {
    pub width: f64,
    pub height: f64,
    pub shapes: Vec<Shape>,
    targets: Vec<(Frame, Action)>,
}

type Cursor = Option<(f64, f64)>;

const MARGIN: f64 = 8.0;
const WIDTH: f64 = 320.0;
const ROW: f64 = 22.0;
const HEADER: f64 = 30.0;
const CARD: Color = Color(Hue::Gray, 0.1);
const CPU_PROCESSES: usize = 8;
const MEMORY_PROCESSES: usize = 6;
const WARNINGS: usize = 3;
const GROUPS: usize = 4;

pub fn item_width(kind: Kind) -> f64 {
    if kind == Kind::Network { 55.0 } else { 31.0 }
}

/// A menu bar item. Without fresh samples the memory item shows no value, because a
/// normal-looking one would hide that nothing is watching.
pub fn item(kind: Kind, model: &Model, height: f64) -> Scene {
    let mut scene = Scene { width: item_width(kind), height, ..Scene::default() };
    let host = &model.host;
    if kind == Kind::Network {
        let network = host.network.as_ref();
        let rows = [(network.map(|network| network.upload), Hue::Red), (network.map(|network| network.download), Hue::Blue)];
        for (index, (rate, busy)) in rows.into_iter().enumerate() {
            let y = height / 2.0 - 9.5 + index as f64 * 9.5;
            let color = if rate.is_some_and(|rate| rate >= 1_000.0) { busy } else { Hue::Text };
            scene.shapes.push(Shape::Box { frame: frame(0.0, y + 2.0, 6.0, 6.0), radius: 3.0, color: color.into() });
            scene.text(&format::speed_text(rate), frame(7.0, y - 1.0, 48.0, 12.0), 9.0, Face::Light, Align::Right, Hue::Text);
        }
        return scene;
    }
    let (label, value, alert) = match kind {
        Kind::Cpu => ("CPU", host.cpu.as_ref().map(|cpu| cpu.system + cpu.user), None),
        Kind::Gpu => ("GPU", host.gpu, None),
        _ => ("RAM", used_share(model).filter(|_| !model.blind()), model.alert()),
    };
    let color = alert.map_or(Hue::Text, severity_hue);
    let face = if alert.is_some() { Face::Bold } else { Face::Light };
    scene.text(label, frame(0.0, height / 2.0 - 10.0, 31.0, 9.0), 7.0, face, Align::Left, color);
    scene.text(&format::percent(value), frame(0.0, height / 2.0 - 4.0, 34.0, 15.0), 12.0, Face::Regular, Align::Left, color);
    scene
}

pub fn popup(kind: Kind, model: &Model, cursor: Cursor, now_ms: u64) -> Scene {
    let mut page = Page { scene: Scene { width: WIDTH + 2.0 * MARGIN, ..Scene::default() }, y: MARGIN, cursor, now_ms };
    match kind {
        Kind::Network => page.network(model),
        Kind::Cpu => page.cpu(model),
        Kind::Ram => page.memory(model),
        Kind::Gpu => page.gpu(model),
    }
    let mut scene = page.scene;
    scene.height = page.y + MARGIN;
    let pause = if model.paused { "play.circle.fill" } else { "pause.circle.fill" };
    for (x, name, action) in [(6.0, "xmark.circle.fill", Action::Quit), (26.0, pause, Action::TogglePause)] {
        let frame = frame(x, 6.0, 16.0, 16.0);
        scene.shapes.push(Shape::Symbol { name, frame });
        scene.targets.push((frame, action));
    }
    scene
}

fn used_share(model: &Model) -> Option<f64> {
    let memory = model.host.memory.as_ref().filter(|memory| memory.total_bytes > 0)?;
    Some(1.0 - memory.available_bytes as f64 / memory.total_bytes as f64)
}

fn severity_hue(severity: Severity) -> Hue {
    if severity == Severity::Critical { Hue::Red } else { Hue::Orange }
}

/// Close enough to place a unit after its number; the system font is not available here.
fn text_width(text: &str, size: f64) -> f64 {
    text.chars().map(|c| if c == '.' { 0.29 } else if c == 'M' { 0.87 } else { 0.62 }).sum::<f64>() * size
}

/// The points of an arc that turns clockwise from `start` radians.
fn arc((x, y): (f64, f64), radius: f64, start: f64, turn: f64) -> Vec<(f64, f64)> {
    let steps = (turn / (PI / 60.0)).ceil().max(1.0) as usize;
    (0..=steps).map(|step| start - turn * step as f64 / steps as f64).map(|angle| (x + radius * angle.cos(), y - radius * angle.sin())).collect()
}

/// Runs of samples with no gap between neighbours.
fn runs(times: &[u64]) -> Vec<std::ops::Range<usize>> {
    let mut runs = Vec::new();
    let mut start = 0;
    for index in 1..=times.len() {
        if index == times.len() || times[index].saturating_sub(times[index - 1]) > 2 * SAMPLE_MS {
            runs.push(start..index);
            start = index;
        }
    }
    runs
}

impl Scene {
    pub fn action(&self, at: (f64, f64)) -> Option<&Action> {
        self.targets.iter().rev().find(|(frame, _)| frame.contains(at)).map(|(_, action)| action)
    }

    /// What releasing the button at `at` does after pressing it on `pressed`. A signal has no
    /// confirmation, so dragging onto its button or the second half of a double-click sends none.
    pub fn clicked(&self, pressed: Option<Action>, at: (f64, f64), clicks: isize) -> Option<Action> {
        let action = self.action(at).filter(|action| pressed.as_ref() == Some(action))?;
        (clicks == 1 || !matches!(action, Action::Send(..))).then(|| action.clone())
    }

    /// Everything the view says, for assistive technology.
    pub fn spoken(&self) -> String {
        let texts: Vec<&str> = self.shapes.iter().filter_map(|shape| if let Shape::Text { text, .. } = shape { Some(text.as_str()) } else { None }).collect();
        texts.join(" ")
    }

    fn text(&mut self, text: &str, frame: Frame, size: f64, face: Face, align: Align, color: impl Into<Color>) {
        if !text.is_empty() {
            self.shapes.push(Shape::Text { text: text.to_owned(), frame, size, face, align, color: color.into() });
        }
    }
}

struct Page {
    scene: Scene,
    /// The top of the next section.
    y: f64,
    cursor: Cursor,
    now_ms: u64,
}

impl Page {
    fn label(&mut self, text: &str, x: f64, y: f64, size: f64, color: Hue) {
        self.scene.text(text, frame(x, y, MARGIN + WIDTH - x, size + 5.0), size, Face::Regular, Align::Left, color);
    }

    fn value(&mut self, text: &str, y: f64, right: f64) {
        self.scene.text(text, frame(right - 200.0, y, 200.0, 18.0), 13.0, Face::Regular, Align::Right, Hue::Text);
    }

    fn square(&mut self, x: f64, y: f64, radius: f64, color: impl Into<Color>) {
        self.scene.shapes.push(Shape::Box { frame: frame(x, y, 12.0, 12.0), radius, color: color.into() });
    }

    fn header(&mut self, title: &str) -> Frame {
        let area = frame(MARGIN, self.y, WIDTH, HEADER);
        self.scene.text(title, frame(MARGIN, self.y + 7.5, WIDTH, 16.0), 12.0, Face::Medium, Align::Center, Hue::Secondary);
        self.y += HEADER;
        area
    }

    fn row(&mut self, color: Option<Color>, title: &str, value: &str) {
        let x = if let Some(color) = color {
            self.square(MARGIN + 2.0, self.y + 5.0, 2.0, color);
            MARGIN + 20.0
        } else {
            MARGIN + 2.0
        };
        self.label(title, x, self.y + 3.0, 12.0, Hue::Secondary);
        self.value(value, self.y + 2.5, MARGIN + WIDTH - 2.0);
        self.y += ROW;
    }

    fn card(&mut self, height: f64) -> Frame {
        let area = frame(MARGIN, self.y, WIDTH, height);
        self.scene.shapes.push(Shape::Box { frame: area, radius: 3.0, color: CARD });
        self.y += height;
        area
    }

    fn highlight(&mut self, area: Frame, selected: bool) {
        let hovered = self.cursor.is_some_and(|cursor| area.contains(cursor));
        if selected || hovered {
            self.scene.shapes.push(Shape::Box { frame: area, radius: 4.0, color: Color(Hue::Text, if selected { 0.14 } else { 0.08 }) });
        }
    }

    fn arcs(&mut self, center: (f64, f64), radius: f64, (start, span): (f64, f64), round: bool, parts: &[(f64, Color)]) {
        let mut angle = start;
        for (share, color) in parts {
            let turn = share.clamp(0.0, 1.0) * span;
            self.scene.shapes.push(Shape::Line { points: arc(center, radius, angle, turn), width: 7.0, round, color: *color });
            angle -= turn;
        }
    }

    /// The large usage ring at the top of the CPU and memory views.
    fn ring(&mut self, total: Option<f64>, parts: &[(f64, Color)]) {
        let center = (MARGIN + WIDTH / 2.0, self.y + 45.0);
        let used: f64 = parts.iter().map(|(share, _)| share).sum();
        let mut parts = parts.to_vec();
        parts.push(((1.0 - used).max(0.0), Color(Hue::Gray, 0.5)));
        self.arcs(center, 31.5, (FRAC_PI_2, 2.0 * PI), false, &parts);
        self.scene.text(&format::percent(total), frame(center.0 - 30.0, center.1 - 9.5, 60.0, 19.0), 15.0, Face::Regular, Align::Center, Hue::Text);
        self.y += 90.0;
    }

    fn pressure_gauge(&mut self, center: (f64, f64), level: Option<usize>) {
        const OPENING: (f64, f64) = (1.25 * PI, 1.5 * PI);
        self.arcs(center, 21.5, OPENING, true, &[Hue::Green, Hue::Yellow, Hue::Red].map(|hue| (1.0 / 3.0, hue.into())));
        let text = level.map_or("--".to_owned(), |level| (level + 1).to_string());
        self.scene.text(&text, frame(center.0 - 20.0, center.1 + 4.0, 40.0, 12.0), 9.0, Face::Regular, Align::Center, Hue::Text);
        if let Some(level) = level {
            let angle = OPENING.0 - (level as f64 + 0.5) / 3.0 * OPENING.1;
            let at = |length: f64, angle: f64| (center.0 + length * angle.cos(), center.1 - length * angle.sin());
            let needle = vec![at(18.0, angle), at(2.0, angle + FRAC_PI_2), at(2.0, angle - FRAC_PI_2)];
            self.scene.shapes.push(Shape::Area { points: needle, top: Hue::Blue.into(), bottom: Hue::Blue.into() });
            self.scene.shapes.push(Shape::Box { frame: frame(center.0 - 2.0, center.1 - 2.0, 4.0, 4.0), radius: 2.0, color: Hue::Blue.into() });
        }
    }

    fn time_x(&self, area: Frame, wall_ms: u64) -> f64 {
        let age = self.now_ms.saturating_sub(wall_ms).min(WINDOW_MS);
        area.x + area.width * (1.0 - age as f64 / WINDOW_MS as f64)
    }

    fn gaps(&mut self, area: Frame, times: &[u64]) {
        let half = area.width * SAMPLE_MS as f64 / WINDOW_MS as f64 / 2.0;
        for pair in runs(times).windows(2) {
            let (left, right) = (self.time_x(area, times[pair[0].end - 1]) + half, self.time_x(area, times[pair[1].start]) - half);
            if right > left {
                self.scene.shapes.push(Shape::Box { frame: frame(left, area.y, right - left, area.height), radius: 0.0, color: Color(Hue::Tertiary, 0.14) });
            }
        }
    }

    /// Names the sample nearest the pointer.
    fn tooltip(&mut self, area: Frame, points: &[(f64, f64)], text: impl Fn(usize) -> String) {
        let Some(cursor) = self.cursor.filter(|cursor| area.contains(*cursor)) else { return };
        let distance = |index: &usize| (points[*index].0 - cursor.0).abs();
        let Some(nearest) = (0..points.len()).min_by(|a, b| distance(a).total_cmp(&distance(b))) else { return };
        self.scene.shapes.push(Shape::Line { points: vec![(cursor.0, area.y), (cursor.0, area.y + area.height)], width: 0.5, round: false, color: Hue::Tertiary.into() });
        self.tag(&text(nearest), points[nearest], area);
    }

    fn tag(&mut self, text: &str, (x, y): (f64, f64), area: Frame) {
        let width = text_width(text, 12.0) + 8.0;
        let x = if x + 4.0 + width > area.x + area.width { x - 4.0 - width } else { x + 4.0 };
        let tag = frame(x, (y - 8.0).clamp(area.y, area.y + area.height - 16.0), width, 16.0);
        self.scene.shapes.push(Shape::Box { frame: tag, radius: 2.0, color: Color(Hue::Background, 0.85) });
        self.scene.text(text, tag, 12.0, Face::Regular, Align::Center, Hue::Text);
    }

    /// A filled line that grows up from the bottom, or down from the top when `hanging`.
    fn line_chart(&mut self, area: Frame, samples: &VecDeque<Point>, color: Hue, max: f64, hanging: bool, text: fn(f64) -> String) {
        let times: Vec<u64> = samples.iter().map(|sample| sample.wall_ms).collect();
        let points: Vec<(f64, f64)> = samples
            .iter()
            .map(|sample| {
                let height = if max > 0.0 { (sample.value / max).clamp(0.0, 1.0) * area.height } else { 0.0 };
                (self.time_x(area, sample.wall_ms), if hanging { area.y + height } else { area.y + area.height - height })
            })
            .collect();
        self.gaps(area, &times);
        let baseline = if hanging { area.y } else { area.y + area.height };
        for run in runs(&times).into_iter().filter(|run| run.len() > 1) {
            let line = points[run].to_vec();
            let mut fill = line.clone();
            fill.extend([(line[line.len() - 1].0, baseline), (line[0].0, baseline)]);
            self.scene.shapes.push(Shape::Area { points: fill, top: color.into(), bottom: Color(color, 0.5) });
            self.scene.shapes.push(Shape::Line { points: line, width: 0.5, round: false, color: color.into() });
        }
        self.tooltip(area, &points, |index| text(samples[index].value));
    }

    /// Shares of a whole on top of each other, the first at the bottom.
    fn stacked_chart(&mut self, area: Frame, layers: &[(&VecDeque<Point>, Color)]) {
        let times: Vec<u64> = layers[0].0.iter().map(|sample| sample.wall_ms).collect();
        self.gaps(area, &times);
        let xs: Vec<f64> = times.iter().map(|time| self.time_x(area, *time)).collect();
        let mut totals = vec![0.0; times.len()];
        let height = |total: f64| area.y + area.height * (1.0 - total.clamp(0.0, 1.0));
        for (samples, Color(hue, alpha)) in layers {
            let below = totals.clone();
            totals.iter_mut().zip(*samples).for_each(|(total, sample)| *total += sample.value);
            for run in runs(&times).into_iter().filter(|run| run.len() > 1) {
                let line: Vec<_> = run.clone().map(|index| (xs[index], height(totals[index]))).collect();
                let mut fill = line.clone();
                fill.extend(run.rev().map(|index| (xs[index], height(below[index]))));
                let color = Color(*hue, 0.55 * alpha);
                self.scene.shapes.push(Shape::Area { points: fill, top: color, bottom: color });
                self.scene.shapes.push(Shape::Line { points: line, width: 0.5, round: false, color: Color(*hue, 0.9 * alpha) });
            }
        }
        let tops: Vec<_> = xs.iter().zip(&totals).map(|(x, total)| (*x, height(*total))).collect();
        self.tooltip(area, &tops, |index| format::percent(Some(totals[index])));
    }

    fn core_columns(&mut self, area: Frame, cores: &[f64], performance_cores: Option<usize>) {
        const BLOCKS: usize = 16;
        let part = area.width / cores.len() as f64;
        let height = (area.height - 3.0) / BLOCKS as f64;
        for (index, value) in cores.iter().enumerate() {
            let Color(hue, alpha) = match performance_cores {
                Some(fast) if index + fast >= cores.len() => Hue::Orange.into(),
                Some(_) => Color(Hue::Teal, 0.38),
                None => Color(Hue::Accent, 0.75),
            };
            let column = frame(area.x + index as f64 * part, area.y, part - 2.0, area.height);
            self.scene.shapes.push(Shape::Box { frame: column, radius: 3.0, color: Color(hue, 0.07) });
            let lit = (value * BLOCKS as f64).round() as usize;
            for block in 0..BLOCKS {
                let y = area.y + area.height - 2.0 - (block + 1) as f64 * height + 1.0;
                let color = Color(hue, if block < lit { alpha } else { 0.14 });
                self.scene.shapes.push(Shape::Box { frame: frame(column.x + 2.0, y, column.width - 4.0, height - 1.0), radius: 1.0, color });
            }
        }
        if let Some(cursor) = self.cursor.filter(|cursor| area.contains(*cursor))
            && let Some(value) = cores.get(((cursor.0 - area.x) / part) as usize)
        {
            self.tag(&format::percent(Some(*value)), cursor, area);
        }
    }

    fn network(&mut self, model: &Model) {
        let usage = model.host.network.as_ref();
        let halves = [("Downloading", usage.map(|usage| usage.download), Hue::Blue), ("Uploading", usage.map(|usage| usage.upload), Hue::Red)];
        for (index, (title, rate, color)) in halves.into_iter().enumerate() {
            let center = MARGIN + WIDTH / 4.0 + index as f64 * WIDTH / 2.0;
            let (number, unit) = format::speed(rate);
            let (number_width, unit_width) = (text_width(&number, 26.0), text_width(unit, 13.0));
            let split = center + (number_width - unit_width) / 2.0;
            self.scene.text(&number, frame(split - 120.0, self.y + 21.0, 120.0, 32.0), 26.0, Face::Light, Align::Right, Hue::Text);
            self.scene.text(unit, frame(split + 4.0, self.y + 32.0, 60.0, 17.0), 13.0, Face::Light, Align::Left, Hue::Text);
            let left = center - (16.0 + text_width(title, 11.0)) / 2.0;
            self.square(left, self.y + 54.0, 4.0, color);
            self.label(title, left + 16.0, self.y + 52.0, 12.0, Hue::Text);
        }
        self.y += 90.0;

        self.header("Usage history");
        let card = self.card(90.0);
        let half = card.height / 2.0 - 1.0;
        for (series, color, y, hanging) in [(Series::Upload, Hue::Red, card.y + 1.0, false), (Series::Download, Hue::Blue, card.y + 1.0 + half, true)] {
            let samples = model.host.history(series);
            let max = samples.iter().map(|sample| sample.value).fold(0.0, f64::max);
            self.line_chart(frame(card.x, y, card.width, half), samples, color, max, hanging, |value| format::speed_text(Some(value)));
        }

        self.header("Details");
        self.row(Some(Hue::Red.into()), "Total upload:", &format::optional_bytes(usage.map(|usage| usage.total_up)));
        self.row(Some(Hue::Blue.into()), "Total download:", &format::optional_bytes(usage.map(|usage| usage.total_down)));
        self.row(None, "Busiest interface:", usage.and_then(|usage| usage.busiest.as_deref()).unwrap_or("--"));
    }

    fn cpu(&mut self, model: &Model) {
        let host = &model.host;
        let (system, user) = (host.cpu.as_ref().map(|cpu| cpu.system), host.cpu.as_ref().map(|cpu| cpu.user));
        self.ring(system.zip(user).map(|(system, user)| system + user), &[(system.unwrap_or(0.0), Hue::Red.into()), (user.unwrap_or(0.0), Hue::Blue.into())]);

        self.header("Usage history");
        let card = self.card(70.0);
        self.stacked_chart(card, &[(host.history(Series::System), Hue::Red.into()), (host.history(Series::User), Hue::Blue.into())]);
        let card = self.card(50.0);
        if let Some(cpu) = &host.cpu {
            self.core_columns(frame(card.x + 2.0, card.y + 2.0, card.width - 4.0, card.height - 4.0), &cpu.cores, cpu.performance_cores);
        }

        self.header("Details");
        self.row(Some(Hue::Red.into()), "System:", &format::percent(system));
        self.row(Some(Hue::Blue.into()), "User:", &format::percent(user));
        self.processes(model, &model.top_by_cpu(CPU_PROCESSES), CPU_PROCESSES, |process| process.cpu_percent.map(|percent| format!("{percent}%")));
    }

    fn memory(&mut self, model: &Model) {
        let host = &model.host;
        let memory = host.memory.as_ref();
        let share = |bytes: Option<u64>| memory.filter(|memory| memory.total_bytes > 0).map_or(0.0, |memory| bytes.unwrap_or(0) as f64 / memory.total_bytes as f64);
        let (app, wired, compressed) = (memory.and_then(|memory| memory.app_bytes), memory.and_then(|memory| memory.wired_bytes), memory.and_then(|memory| memory.compressed_bytes));
        self.pressure_gauge((MARGIN + 58.5, self.y + 55.0), model.pressure_index());
        self.ring(used_share(model), &[(share(app), Hue::Blue.into()), (share(wired), Hue::Orange.into()), (share(compressed), Hue::Pink.into())]);

        self.warnings(model);
        self.header("Usage history");
        let card = self.card(90.0);
        let layers = [(Series::App, Hue::Blue.into()), (Series::Wired, Hue::Orange.into()), (Series::Compressed, Hue::Pink.into()), (Series::Free, Color(Hue::Gray, 0.6))];
        self.stacked_chart(card, &layers.map(|(series, color)| (host.history(series), color)));

        self.header("Details");
        self.row(None, "Used:", &format::optional_bytes(memory.map(|memory| memory.total_bytes.saturating_sub(memory.available_bytes))));
        self.row(Some(Hue::Blue.into()), "App:", &format::optional_bytes(app));
        self.row(Some(Hue::Orange.into()), "Wired:", &format::optional_bytes(wired));
        self.row(Some(Hue::Pink.into()), "Compressed:", &format::optional_bytes(compressed));
        self.row(Some(Color(Hue::Gray, 0.5)), "Free:", &format::optional_bytes(memory.map(|memory| memory.available_bytes)));
        self.row(None, "Swap:", &memory.map_or("--".to_owned(), |memory| format!("{} of {}", format::bytes(memory.swap_used_bytes), format::bytes(memory.swap_total_bytes))));

        self.owners(model);
        self.processes(model, &model.top_by_memory(MEMORY_PROCESSES), MEMORY_PROCESSES, |process| memory_text(process));
    }

    fn gpu(&mut self, model: &Model) {
        let center = MARGIN + WIDTH / 2.0;
        self.scene.text("GPU", frame(center - 60.0, self.y + 3.0, 120.0, 18.0), 13.0, Face::Regular, Align::Center, Hue::Secondary);
        let used = model.host.gpu.unwrap_or(0.0);
        let ring = (center, self.y + 49.0);
        self.arcs(ring, 21.5, (1.25 * PI, 1.5 * PI), true, &[(1.0, Color(Hue::Gray, 0.5))]);
        if used > 0.0 {
            self.arcs(ring, 21.5, (1.25 * PI, 1.5 * PI), true, &[(used, Hue::Accent.into())]);
        }
        self.scene.text(&format::percent(model.host.gpu), frame(center - 20.0, ring.1 - 7.0, 40.0, 14.0), 10.0, Face::Regular, Align::Center, Hue::Text);
        let area = frame(MARGIN + 8.0, self.y + 90.0, WIDTH - 16.0, 60.0);
        self.scene.shapes.push(Shape::Box { frame: area, radius: 3.0, color: CARD });
        self.line_chart(area, model.host.history(Series::Gpu), Hue::Accent, 1.0, false, |value| format::percent(Some(value)));
        self.y += 158.0;
    }

    fn warnings(&mut self, model: &Model) {
        let warnings = model.warnings();
        let title = if model.disconnection_reason().is_some() { "Last known warnings" } else { "Warnings" };
        let hidden = if warnings.len() > WARNINGS { format!(" ({WARNINGS} of {})", warnings.len()) } else { String::new() };
        self.header(&format!("{title}{hidden}"));
        self.row(None, "Collector:", &model.connection_text(self.now_ms));
        if warnings.is_empty() {
            // Silence from a collector that is not watching is not an all-clear.
            let text = model.disconnection_reason().unwrap_or(if model.blind() { "Warnings are unknown" } else { "No warnings" });
            self.scene.text(text, frame(MARGIN + 20.0, self.y + 3.0, WIDTH - 22.0, 17.0), 12.0, Face::Regular, Align::Left, Hue::Secondary);
        }
        for (index, line) in warnings.iter().take(WARNINGS).enumerate() {
            let y = self.y + index as f64 * 34.0;
            let (mark, text) = line.severity.map_or((Hue::Gray, Hue::Secondary), |severity| (severity_hue(severity), Hue::Text));
            self.square(MARGIN + 2.0, y + 5.0, 2.0, mark);
            self.scene.text(&line.title, frame(MARGIN + 20.0, y + 3.0, WIDTH - 140.0, 17.0), 12.0, Face::Regular, Align::Left, text);
            self.scene.text(&line.value, frame(MARGIN + WIDTH - 122.0, y + 3.0, 120.0, 17.0), 12.0, Face::Regular, Align::Right, Hue::Text);
            self.label(&line.detail, MARGIN + 20.0, y + 19.0, 11.0, Hue::Secondary);
        }
        self.y += WARNINGS as f64 * 34.0;
    }

    fn owners(&mut self, model: &Model) {
        let header = self.header(if model.grouping == Grouping::Agent { "Agents ⇄" } else { "Repositories ⇄" });
        self.scene.targets.push((header, Action::ToggleGrouping));
        for (index, group) in model.groups().iter().take(GROUPS).enumerate() {
            let area = frame(MARGIN, self.y + index as f64 * ROW, WIDTH, ROW);
            self.highlight(area, model.owner.as_ref() == Some(&group.name));
            self.scene.text(&format!("{} ({})", group.name, group.count), frame(area.x + 4.0, area.y + 3.0, 220.0, 17.0), 12.0, Face::Regular, Align::Left, Hue::Secondary);
            self.value(&format::bytes(group.bytes), area.y + 2.5, MARGIN + WIDTH - 4.0);
            self.scene.targets.push((area, Action::ToggleOwner(group.name.clone())));
        }
        self.y += GROUPS as f64 * ROW;
    }

    fn processes(&mut self, model: &Model, processes: &[&ProcessView], count: usize, value: fn(&ProcessView) -> Option<String>) {
        self.header("Top processes");
        for (index, process) in processes.iter().enumerate() {
            let area = frame(MARGIN, self.y + index as f64 * ROW, WIDTH, ROW);
            let selected = model.selected == Some(process.key);
            self.highlight(area, selected);
            self.scene.targets.push((area, Action::ToggleProcess(process.key)));
            self.scene.text(&process.key.pid.to_string(), frame(area.x + 2.0, area.y + 4.0, 46.0, 15.0), 11.0, Face::Digits, Align::Right, Hue::Secondary);
            self.scene.text(&process.name, frame(area.x + 56.0, area.y + 3.0, 180.0, 17.0), 12.0, Face::Regular, Align::Left, Hue::Secondary);
            if !selected {
                self.value(&value(process).unwrap_or_default(), area.y + 2.5, MARGIN + WIDTH - 10.0);
                continue;
            }
            for (x, title, signal) in [(area.x + 240.0, "TERM", Signal::Terminate), (area.x + 280.0, "KILL", Signal::Kill)] {
                let button = frame(x, area.y + 2.0, 36.0, 18.0);
                let pressed = self.cursor.is_some_and(|cursor| button.contains(cursor));
                self.scene.shapes.push(Shape::Box { frame: button, radius: 4.0, color: if pressed { Hue::Red.into() } else { Color(Hue::Text, 0.18) } });
                self.scene.text(title, frame(x, area.y + 4.5, 36.0, 14.0), 10.0, Face::Bold, Align::Center, if pressed { Hue::Background } else { Hue::Text });
                self.scene.targets.push((button, Action::Send(process.key, signal)));
            }
        }
        self.y += count as f64 * ROW;
        if let Some(process) = processes.iter().find(|process| model.selected == Some(process.key)) {
            self.label(&ownership(process), MARGIN + 4.0, self.y + 4.0, 11.0, Hue::Secondary);
            let command = format!("stats explain --pid {}", process.key.pid);
            let area = frame(MARGIN + 4.0, self.y + 20.0, WIDTH - 8.0, 14.0);
            self.scene.text(&format!("{command}  (click to copy)"), area, 10.0, Face::Mono, Align::Left, Hue::Secondary);
            self.scene.targets.push((area, Action::Copy(command)));
        } else if let Some(text) = model.signal_result.as_deref().or((!processes.is_empty()).then_some("Select a process to see its owner or stop it")) {
            self.label(text, MARGIN + 4.0, self.y + 4.0, 11.0, Hue::Secondary);
        }
        self.y += 36.0;
    }
}

fn memory_text(process: &ProcessView) -> Option<String> {
    memory(process).map(format::bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Fixture, Poll};

    fn model() -> Model {
        let mut fixture = Fixture::read("fixtures/fixture.json".as_ref()).unwrap();
        let mut model = Model::default();
        model.apply(Ok(Poll { asked_ms: 1_000, status: fixture.status, processes: fixture.processes, host: fixture.hosts.pop() }), 1_000);
        model
    }

    fn click(scene: &Scene, text: &str) -> Option<Action> {
        let frame = scene.shapes.iter().find_map(|shape| match shape {
            Shape::Text { text: shown, frame, .. } if shown == text => Some(*frame),
            _ => None,
        })?;
        scene.action((frame.x + frame.width / 2.0, frame.y + frame.height / 2.0)).cloned()
    }

    #[test]
    fn only_the_selected_process_offers_signals() {
        for kind in [Kind::Cpu, Kind::Ram] {
            let mut model = model();
            let scene = popup(kind, &model, None, 1_000);
            assert_eq!(click(&scene, "TERM"), None);
            let Some(Action::ToggleProcess(key)) = click(&scene, "linker") else { panic!("the row selects its process") };
            assert_eq!(key.pid, 4242);

            model.selected = Some(key);
            let scene = popup(kind, &model, None, 1_000);
            assert_eq!(click(&scene, "TERM"), Some(Action::Send(key, Signal::Terminate)));
            assert_eq!(click(&scene, "KILL"), Some(Action::Send(key, Signal::Kill)));
            assert_eq!(click(&scene, "linker"), Some(Action::ToggleProcess(key)));
            assert_eq!(scene.shapes.iter().filter(|shape| matches!(shape, Shape::Text { text, .. } if text == "KILL")).count(), 1);
        }
    }

    #[test]
    fn a_signal_needs_one_click_that_starts_and_ends_on_its_button() {
        let key = ProcessKey { pid: 4242, start: 1 };
        let kill = Action::Send(key, Signal::Kill);
        let row = (frame(0.0, 0.0, 100.0, 20.0), Action::ToggleProcess(key));
        let scene = Scene { targets: vec![row, (frame(50.0, 0.0, 50.0, 20.0), kill.clone())], ..Scene::default() };
        let (on_row, on_kill) = ((10.0, 10.0), (60.0, 10.0));
        assert_eq!(scene.clicked(Some(kill.clone()), on_kill, 1), Some(kill.clone()));
        assert_eq!(scene.clicked(Some(kill.clone()), on_kill, 2), None);
        assert_eq!(scene.clicked(Some(Action::ToggleProcess(key)), on_kill, 1), None);
        assert_eq!(scene.clicked(Some(kill), on_row, 1), None);
        assert_eq!(scene.clicked(None, on_kill, 1), None);
        assert_eq!(scene.clicked(Some(Action::ToggleProcess(key)), on_row, 2), Some(Action::ToggleProcess(key)));
    }

    #[test]
    fn popups_keep_their_size_whatever_they_show() {
        for kind in Kind::ALL {
            let (empty, full) = (popup(kind, &Model::default(), None, 1_000), popup(kind, &model(), None, 1_000));
            assert_eq!((empty.width, empty.height), (full.width, full.height));
        }
    }

    #[test]
    fn the_memory_item_shows_no_number_without_samples() {
        let mut model = model();
        assert!(item(Kind::Ram, &model, 24.0).spoken().contains('%'));
        model.apply(Err("connection refused".to_owned()), 2_000);
        assert_eq!(item(Kind::Ram, &model, 24.0).spoken(), "RAM --");
    }
}
