use ratatui::Frame;
use ratatui::layout::{Alignment, Constraint, Layout, Rect};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, Cell, Paragraph, Row, Table, Wrap};

use crate::tui::app::{App_, InputMode};
use crate::tui::theme::Theme;
use crate::tui::{format_bytes, slice_from_display_col};

pub fn render(f: &mut Frame, app: &mut App_, area: Rect) {
    let chunks = Layout::vertical([Constraint::Length(2), Constraint::Min(5)]).split(area);

    render_search_bar(f, app, chunks[0]);
    render_content(f, app, chunks[1]);
}

fn render_search_bar(f: &mut Frame, app: &App_, area: Rect) {
    let t = app.theme;
    let is_active = app.input_mode == InputMode::SearchInput;
    let platform_badge = format!("[{}]", app.search_platform.display_name());
    let prefix_width = 2 + platform_badge.len() + 2;

    let avail_input_w = (area.width as usize).saturating_sub(prefix_width + 1);
    let scroll = if is_active && avail_input_w > 0 {
        app.search_input.visual_scroll(avail_input_w)
    } else {
        0
    };

    let input_text = app.search_input.value();
    let visible_input = slice_from_display_col(input_text, scroll);
    let display = if input_text.is_empty() && !is_active {
        Line::from(vec![
            Span::styled("  ", t.label),
            Span::styled(platform_badge, t.accent_bold),
            Span::styled(
                format!(
                    "  Search {} apps... (press / to search, p to switch platform)",
                    app.search_platform.display_name()
                ),
                t.input_placeholder,
            ),
        ])
    } else {
        Line::from(vec![
            Span::styled("  ", t.label),
            Span::styled(platform_badge, t.accent_bold),
            Span::styled("  ", t.label),
            Span::styled(visible_input, t.input_active),
        ])
    };

    let border_style = if is_active {
        t.border_active
    } else {
        t.border_dim
    };

    let input = Paragraph::new(display).block(
        Block::default()
            .borders(Borders::BOTTOM)
            .border_style(border_style),
    );
    f.render_widget(input, area);

    if is_active && area.width > 0 {
        let rel_cursor = app.search_input.visual_cursor().saturating_sub(scroll);
        let cursor_x = area
            .x
            .saturating_add(prefix_width as u16)
            .saturating_add(rel_cursor as u16)
            .min(area.x + area.width.saturating_sub(1));
        let cursor_y = area.y;
        f.set_cursor_position((cursor_x, cursor_y));
    }
}

fn render_content(f: &mut Frame, app: &mut App_, area: Rect) {
    let t = app.theme;
    let plat_name = app.search_platform.display_name();
    let pkg_ext = app.search_platform.package_extension();

    if app.search_results.is_empty() {
        let msg = if app.is_loading {
            vec![
                Line::from(""),
                Line::from(""),
                Line::from(Span::styled(
                    format!("  Searching {plat_name} App Store..."),
                    t.warning,
                )),
            ]
        } else {
            let action_hint = if app.search_platform.supports_ios_ota_install() {
                format!(
                    "  Then d to download .{pkg_ext}, v for older versions, i to OTA install, b to purchase, p to cycle platform"
                )
            } else {
                format!(
                    "  Then d to download .{pkg_ext} ({plat_name}), v for older versions, b to purchase, p to cycle platform"
                )
            };
            vec![
                Line::from(""),
                Line::from(""),
                Line::from(""),
                Line::from(Span::styled("  ipatool", t.title)),
                Line::from(""),
                Line::from(Span::styled(
                    format!(
                        "  Press / to search for {plat_name} apps (iPhone / iPad / tvOS / macOS / visionOS)"
                    ),
                    t.label,
                )),
                Line::from(Span::styled(action_hint, t.label)),
            ]
        };
        let p = Paragraph::new(msg)
            .alignment(Alignment::Left)
            .wrap(Wrap { trim: false });
        f.render_widget(p, area);
        return;
    }

    let chunks =
        Layout::horizontal([Constraint::Percentage(60), Constraint::Percentage(40)]).split(area);

    render_table(f, app, chunks[0]);
    render_detail(f, app, chunks[1]);
}

fn render_table(f: &mut Frame, app: &mut App_, area: Rect) {
    let t = app.theme;
    let header = Row::new(vec![
        Cell::from("  Name"),
        Cell::from("Bundle ID"),
        Cell::from("Ver"),
        Cell::from("Price"),
    ])
    .style(t.table_header)
    .height(1);

    let rows: Vec<Row> = app
        .search_results
        .iter()
        .map(|a| {
            Row::new(vec![
                Cell::from(format!("  {}", a.name)),
                Cell::from(a.bundle_id.clone()),
                Cell::from(a.version.clone().unwrap_or_default()),
                Cell::from(a.price_label()),
            ])
        })
        .collect();

    let table = Table::new(
        rows,
        [
            Constraint::Percentage(35),
            Constraint::Percentage(35),
            Constraint::Percentage(15),
            Constraint::Percentage(15),
        ],
    )
    .header(header)
    .row_highlight_style(t.table_selected)
    .highlight_symbol(" > ");

    f.render_stateful_widget(table, area, &mut app.search_table_state);
}

fn render_detail(f: &mut Frame, app: &App_, area: Rect) {
    let t = app.theme;
    let block = Block::default()
        .borders(Borders::LEFT)
        .border_style(t.border_dim);

    let Some(selected) = &app.selected_detail else {
        let p = Paragraph::new(vec![
            Line::from(""),
            Line::from(Span::styled("  Select an app", t.label)),
        ])
        .block(block);
        f.render_widget(p, area);
        return;
    };

    let price = selected.price_label();

    let artist = selected
        .extra
        .get("artistName")
        .and_then(|v| v.as_str())
        .unwrap_or("Unknown");

    let genre = selected
        .extra
        .get("primaryGenreName")
        .and_then(|v| v.as_str())
        .unwrap_or("—");

    let rating = selected
        .extra
        .get("averageUserRating")
        .and_then(|v| v.as_f64())
        .map(|r| format!("{r:.1}"))
        .unwrap_or_else(|| "—".to_string());

    let size = selected
        .extra
        .get("fileSizeBytes")
        .and_then(|v| v.as_str().or_else(|| v.as_u64().map(|_| "")))
        .and_then(|s| {
            if s.is_empty() {
                selected
                    .extra
                    .get("fileSizeBytes")
                    .and_then(|v| v.as_u64())
                    .map(format_bytes)
            } else {
                s.parse::<u64>().ok().map(format_bytes)
            }
        })
        .unwrap_or_else(|| "—".to_string());

    let app_id_str = selected.id.to_string();
    let platform_info = format!(
        "{} (.{})",
        app.search_platform.display_name(),
        app.search_platform.package_extension()
    );

    let mut action_spans = vec![
        Span::styled("  d", t.accent_bold),
        Span::styled(
            format!(" download .{}  ", app.search_platform.package_extension()),
            t.label,
        ),
        Span::styled("v", t.accent_bold),
        Span::styled(" versions  ", t.label),
    ];
    if app.search_platform.supports_ios_ota_install() {
        action_spans.push(Span::styled("i", t.accent_bold));
        action_spans.push(Span::styled(" install  ", t.label));
    }
    action_spans.push(Span::styled("b", t.accent_bold));
    action_spans.push(Span::styled(" purchase  ", t.label));
    action_spans.push(Span::styled("p", t.accent_bold));
    action_spans.push(Span::styled(" platform", t.label));

    let lines = vec![
        Line::from(""),
        Line::from(Span::styled(format!("  {}", selected.name), t.title)),
        Line::from(Span::styled(format!("  {artist}"), t.label)),
        Line::from(""),
        detail_line("  Platform", &platform_info, &t),
        detail_line("  Bundle", &selected.bundle_id, &t),
        detail_line("  Version", selected.version.as_deref().unwrap_or("—"), &t),
        detail_line("  ID", &app_id_str, &t),
        detail_line("  Price", &price, &t),
        detail_line("  Genre", genre, &t),
        detail_line("  Rating", &rating, &t),
        detail_line("  Size", &size, &t),
        Line::from(""),
        Line::from(action_spans),
    ];

    let p = Paragraph::new(lines).block(block).wrap(Wrap { trim: true });
    f.render_widget(p, area);
}

fn detail_line<'a>(label: &'a str, value: &'a str, theme: &Theme) -> Line<'a> {
    Line::from(vec![
        Span::styled(format!("{label}: "), theme.label),
        Span::styled(value, theme.value),
    ])
}
