//! The extension decorations of a text editor (`createTextEditorDecorationType` and `setDecorations`), drawn as
//! decorationRenderOptions.ts turns them into CSS: background, outline and border boxes per line (the whole line with
//! `isWholeLine`), text color, font style and opacity over the range, the `before` and `after` content text as
//! injected text, and overview ruler marks.

use std::ops::Range;

use gpui::{AnyElement, Div, FontStyle, FontWeight, HighlightStyle, Rgba, UnderlineStyle, div, prelude::*, px};

use super::Workbench;
use crate::editor::decoration_types::{DecorationColor, DecorationStyle, Stroke, TextDecoration};
use crate::editor::injected_text::{InjectedText, InjectionOwner, WrapWidth, LineLayout};
use crate::editor::{OpenEditor, expand_tabs};
use crate::theme::parse_hex;

impl Workbench {
    /// The style of one decoration: its type's options with the decoration's own `renderOptions` over them.
    fn decoration_style(&self, decoration: &TextDecoration) -> Option<DecorationStyle> {
        // referencesWidget.css `.reference-decoration` and the hierarchy peeks' alike, their previews' own decoration types.
        let reference = serde_json::json!({ "backgroundColor": { "id": "peekViewEditor.matchHighlightBackground" }, "border": "2px solid", "borderColor": { "id": "peekViewEditor.matchHighlightBorder" } });
        // findWidget.ts theming: `.findMatch` and `.findMatchInline`.
        let find_border = if self.theme.kind.is_high_contrast() { "1px dotted" } else { "1px solid" };
        let find_match = serde_json::json!({ "backgroundColor": { "id": "editor.findMatchHighlightBackground" }, "border": find_border, "borderColor": { "id": "editor.findMatchHighlightBorder" }, "color": { "id": "editor.findMatchHighlightForeground" }, "overviewRulerColor": { "id": "editorOverviewRuler.findMatchForeground" }, "overviewRulerLane": 2 });
        let test_message;
        let options = match decoration.key.as_str() {
            super::super::references_peek::REFERENCE_DECORATION | super::super::hierarchy_peek::HIERARCHY_DECORATION => &reference,
            super::super::output_view::FILTER_MATCH_DECORATION => &find_match,
            key if key.starts_with(super::super::testing_message_colorizer::PREFIX) => {
                test_message = super::super::testing_message_colorizer::decoration_options(key);
                &test_message
            }
            key => self.editors.decoration_types.get(key)?,
        };
        let dark = !self.theme.kind.is_light();
        let mut style = DecorationStyle::from_options(options, dark);
        if let Some(own) = &decoration.render_options {
            let own = DecorationStyle::from_options(own, dark);
            style.before = own.before.or(style.before);
            style.after = own.after.or(style.after);
        }
        Some(style)
    }

    fn text_decoration_color(&self, color: &Option<DecorationColor>) -> Option<Rgba> {
        match color.as_ref()? {
            DecorationColor::Theme(id) => self.theme.color(id),
            DecorationColor::Css(css) => css_color(css),
        }
    }

    /// A drawn stroke's width and color; `currentColor` is the decoration's text color, else the editor's.
    fn stroke_color(&self, stroke: &Stroke, style: &DecorationStyle) -> Option<(f32, Rgba)> {
        if !stroke.is_drawn() {
            return None;
        }
        let color = match &stroke.color {
            Some(color) => self.text_decoration_color(&Some(color.clone()))?,
            None => self.text_decoration_color(&style.color).or_else(|| self.theme.color("editor.foreground"))?,
        };
        Some((stroke.width, color))
    }

    /// The boxes of the decorations on model line `line`: a range spans its chars, after the injected text at its
    /// start and before the one at its end (`convertModelRangeToViewRange`).
    pub(super) fn text_decoration_boxes(&self, editor: &OpenEditor, line: usize, scroll_left: f32, layout: &LineLayout, char_width: f32) -> Vec<Div> {
        let line_length = editor.document().lines[line].chars().count();
        let mut boxes = Vec::new();
        for decoration in editor.text_decorations.iter().filter(|decoration| decoration.start.line <= line && line <= decoration.end.line) {
            let Some(style) = self.decoration_style(decoration) else { continue };
            let from = if line == decoration.start.line { decoration.start.column } else { 0 };
            let to = if line == decoration.end.line { decoration.end.column } else { line_length };
            // A whole-line decoration ending at column 0 of its last line does not reach that line (Range of lines).
            if style.is_whole_line && line == decoration.end.line && to == 0 && decoration.end.line > decoration.start.line {
                continue;
            }
            let (left, right) = match style.is_whole_line {
                true => (scroll_left, None),
                false => {
                    let (start, end) = layout.range(from, to);
                    (start * char_width, Some((end - start) * char_width))
                }
            };
            let place = |area: Div, grow: f32| {
                let area = area.absolute().top(px(-grow)).bottom(px(-grow)).left(px(left - grow));
                match right {
                    Some(width) => area.w(px(width + 2. * grow)),
                    None => area.right(px(-grow)),
                }
            };
            // The border sits inside the box (`box-sizing: border-box`).
            let mut area = place(div(), 0.);
            if let Some(background) = self.text_decoration_color(&style.background_color) {
                area = area.bg(background);
            }
            if let Some((width, color)) = self.stroke_color(&style.border, &style) {
                area = area.border(px(width)).border_color(color).when(style.border.style != "solid", |area| area.border_dashed());
            }
            boxes.push(area);
            // The outline is drawn outside the box and takes no room.
            if let Some((width, color)) = self.stroke_color(&style.outline, &style) {
                let outline = place(div(), width).border(px(width)).border_color(color).when(style.outline.style != "solid", |outline| outline.border_dashed());
                boxes.push(outline.debug_selector(move || format!("text-decoration-outline-{line}")));
            }
        }
        boxes
    }

    /// The `before` and `after` content text of `editor`'s decorations as injected text, `id` being twice the
    /// decoration's index, plus one for `after`: upstream draws them as inline spans that move the text behind them.
    // shortcut: the widths are taken when the decorations are set; a theme kind switch that changes a type's content text applies at the next set.
    pub(in crate::workbench) fn decoration_content_text(&self, editor: &OpenEditor) -> Vec<InjectedText> {
        let mut injections = Vec::new();
        for (index, decoration) in editor.text_decorations.iter().enumerate() {
            let Some(style) = self.decoration_style(decoration) else { continue };
            for (side, attachment, position) in [(0, &style.before, decoration.start), (1, &style.after, decoration.end)] {
                let Some(attachment) = attachment.as_ref().filter(|attachment| !attachment.content_text.is_empty()) else { continue };
                let columns = attachment.content_text.chars().count() as f32;
                injections.push(InjectedText { position, columns, content: attachment.content_text.clone(), wrap: WrapWidth::Chars, owner: InjectionOwner::DecorationContent, id: index * 2 + side, at_range_start: side == 0 });
            }
        }
        injections
    }

    /// One `before` or `after` content text, in the editor font with the attachment's colors and font style.
    pub(super) fn decoration_content_element(&self, editor: &OpenEditor, id: usize, left: f32, line_height: f32) -> Option<AnyElement> {
        let style = self.decoration_style(editor.text_decorations.get(id / 2)?)?;
        let attachment = if id % 2 == 0 { style.before } else { style.after }?;
        let mut text = div().absolute().top_0().h(px(line_height)).left(px(left)).whitespace_nowrap().child(attachment.content_text);
        if let Some(color) = self.text_decoration_color(&attachment.color) {
            text = text.text_color(color);
        }
        if let Some(background) = self.text_decoration_color(&attachment.background_color) {
            text = text.bg(background);
        }
        if attachment.font_style.as_deref() == Some("italic") {
            text = text.italic();
        }
        if attachment.font_weight.as_deref().is_some_and(|weight| weight == "bold" || weight.parse::<u16>().is_ok_and(|weight| weight >= 600)) {
            text = text.font_weight(FontWeight::BOLD);
        }
        Some(text.debug_selector(move || format!("decoration-content-{id}")).into_any_element())
    }

    /// The text styles of the decorations on model line `line`, as byte ranges of its tab-expanded text.
    pub(in crate::workbench) fn text_decoration_styles(&self, editor: &OpenEditor, line: usize, tab_size: usize) -> Vec<(Range<usize>, HighlightStyle)> {
        let text = &editor.document().lines[line];
        let byte = |column: usize| expand_tabs(&text.chars().take(column).collect::<String>(), tab_size).len();
        let mut styles = Vec::new();
        for decoration in editor.text_decorations.iter().filter(|decoration| decoration.start.line <= line && line <= decoration.end.line) {
            let Some(style) = self.decoration_style(decoration) else { continue };
            let highlight = HighlightStyle {
                color: self.text_decoration_color(&style.color).map(Into::into),
                font_style: (style.font_style.as_deref() == Some("italic")).then_some(FontStyle::Italic),
                font_weight: style.font_weight.as_deref().filter(|weight| *weight == "bold").map(|_| FontWeight::BOLD),
                fade_out: style.opacity.map(|opacity| 1. - opacity),
                underline: style.text_decoration.as_deref().filter(|decoration| decoration.split(' ').any(|value| value == "underline")).map(|_| UnderlineStyle { thickness: px(1.), color: None, wavy: false }),
                ..Default::default()
            };
            if highlight == HighlightStyle::default() {
                continue;
            }
            let (from, to) = match style.is_whole_line {
                true => (0, text.chars().count()),
                false => (if line == decoration.start.line { decoration.start.column } else { 0 }, if line == decoration.end.line { decoration.end.column } else { text.chars().count() }),
            };
            if from < to {
                styles.push((byte(from)..byte(to), highlight));
            }
        }
        styles.sort_by_key(|(range, _)| range.start);
        styles
    }

    /// `overviewRulerColor` marks: first and last line, color and `OverviewRulerLane`.
    pub(super) fn text_decoration_ruler_marks(&self, editor: &OpenEditor) -> Vec<(usize, usize, Rgba, u64)> {
        let mut marks = Vec::new();
        for decoration in &editor.text_decorations {
            let Some(style) = self.decoration_style(decoration) else { continue };
            if let Some(color) = self.text_decoration_color(&style.overview_ruler_color) {
                marks.push((decoration.start.line, decoration.end.line, color, style.overview_ruler_lane));
            }
        }
        marks
    }
}

/// A CSS color: hex, `rgb()`/`rgba()`, or `transparent`.
fn css_color(css: &str) -> Option<Rgba> {
    let css = css.trim();
    if css == "transparent" {
        return Some(Rgba { r: 0., g: 0., b: 0., a: 0. });
    }
    if let Some(hex) = parse_hex(css) {
        return Some(hex);
    }
    let inner = css.strip_prefix("rgba(").or_else(|| css.strip_prefix("rgb("))?.strip_suffix(')')?;
    let parts: Vec<f32> = inner.split(',').map(|part| part.trim().parse::<f32>()).collect::<Result<_, _>>().ok()?;
    match parts[..] {
        [r, g, b] => Some(Rgba { r: r / 255., g: g / 255., b: b / 255., a: 1. }),
        [r, g, b, a] => Some(Rgba { r: r / 255., g: g / 255., b: b / 255., a }),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::css_color;

    #[test]
    fn css_colors_parse() {
        assert_eq!(css_color("rgba(255, 0, 0, 0.5)").unwrap().a, 0.5);
        assert_eq!(css_color("#00ff00").unwrap().g, 1.);
        assert_eq!(css_color("transparent").unwrap().a, 0.);
        assert!(css_color("red").is_none());
    }
}
