use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, List, ListItem, Paragraph, Wrap};

use crate::tui::app::{App_, InputMode};
use crate::tui::slice_from_display_col;
use crate::tui::theme::Theme;

const WIDE_SPLIT_WIDTH: u16 = 76;

pub fn render(f: &mut Frame, app: &mut App_, area: Rect) {
    if app.accounts.is_empty() || app.showing_login_form {
        render_login_form(f, app, area);
    } else {
        app.fix_account_selection();
        render_saved_accounts(f, app, area);
    }
}

fn render_saved_accounts(f: &mut Frame, app: &mut App_, area: Rect) {
    if area.width >= WIDE_SPLIT_WIDTH {
        let chunks = Layout::horizontal([Constraint::Percentage(46), Constraint::Percentage(54)])
            .split(area);
        render_account_list(f, app, chunks[0]);
        render_account_detail(f, app, chunks[1], Borders::LEFT);
    } else {
        let max_list_h = area.height.saturating_sub(8).max(3);
        let desired_list_h = (app.accounts.len() as u16).saturating_add(2);
        let list_h = desired_list_h.clamp(3.min(area.height), max_list_h.min(area.height));
        let chunks = Layout::vertical([Constraint::Length(list_h), Constraint::Min(1)]).split(area);
        render_account_list(f, app, chunks[0]);
        render_account_detail(f, app, chunks[1], Borders::TOP);
    }
}

fn render_account_list(f: &mut Frame, app: &mut App_, area: Rect) {
    if area.height == 0 || area.width == 0 {
        return;
    }

    let t = app.theme;
    let header_h = if area.height >= 4 { 2 } else { 1 };
    let chunks = Layout::vertical([Constraint::Length(header_h), Constraint::Min(1)]).split(area);

    let title_lines = if header_h == 2 {
        vec![
            Line::from(""),
            Line::from(Span::styled(
                format!("  Accounts ({})", app.accounts.len()),
                t.title,
            )),
        ]
    } else {
        vec![Line::from(Span::styled(
            format!("  Accounts ({})", app.accounts.len()),
            t.title,
        ))]
    };
    f.render_widget(Paragraph::new(title_lines), chunks[0]);

    let items: Vec<ListItem> = app
        .accounts
        .iter()
        .map(|summary| {
            let is_active = app.account_id.as_ref() == Some(&summary.id);
            let marker = if is_active {
                Span::styled("* ", t.success_bold)
            } else {
                Span::styled("  ", t.label)
            };
            let cc = summary.country_code.as_deref().unwrap_or("--");
            let cc_badge = Span::styled(format!("[{cc}] "), t.accent_bold);

            let mut spans = vec![marker, cc_badge];
            if let Some(ref alias) = summary.alias {
                spans.push(Span::styled(format!("{alias}  "), t.title));
            }
            spans.push(Span::styled(summary.email.clone(), t.value));
            ListItem::new(Line::from(spans))
        })
        .collect();

    let list = List::new(items)
        .highlight_style(t.table_selected)
        .highlight_symbol(" > ");

    f.render_stateful_widget(list, chunks[1], &mut app.account_list_state);
}

fn render_account_detail(f: &mut Frame, app: &App_, area: Rect, border: Borders) {
    if area.height == 0 || area.width == 0 {
        return;
    }

    let t = app.theme;
    let block = Block::default().borders(border).border_style(t.border_dim);

    let Some(summary) = app.selected_account_summary() else {
        f.render_widget(
            Paragraph::new(Line::from(Span::styled("  Select an account", t.label))).block(block),
            area,
        );
        return;
    };

    let is_active = app.account_id.as_ref() == Some(&summary.id);

    let status_line = if is_active {
        Line::from(Span::styled("  * Active Session", t.success_bold))
    } else {
        Line::from(Span::styled(
            "  Saved Account (press Enter to switch)",
            t.label,
        ))
    };

    let region = match summary.country_code.as_deref() {
        Some(cc) if !summary.store_front.trim().is_empty() => {
            format!("{cc} ({})", summary.store_front)
        }
        Some(cc) => cc.to_string(),
        None if !summary.store_front.trim().is_empty() => summary.store_front.clone(),
        None => "—".to_string(),
    };
    let name_val = if summary.name.trim().is_empty() {
        "—"
    } else {
        summary.name.as_str()
    };
    let dsid_val = if summary.directory_services_id.trim().is_empty() {
        summary.id.as_str()
    } else {
        summary.directory_services_id.as_str()
    };

    let active_downloads = app
        .downloads
        .iter()
        .filter(|d| d.account_id == summary.id && d.stage.is_active())
        .count();

    let editing_alias = app.input_mode == InputMode::EditAccountAlias
        && app.alias_edit_target.as_ref() == Some(&summary.id);

    let mut detail_lines = vec![
        detail_line("  Email", &summary.email, &t),
        detail_line("  Name", name_val, &t),
        detail_line("  Region", &region, &t),
        detail_line("  DSID", dsid_val, &t),
        detail_line("  Pod", summary.pod.as_deref().unwrap_or("—"), &t),
        detail_line("  Store", &summary.credential_store, &t),
    ];

    if active_downloads > 0 {
        detail_lines.push(Line::from(Span::styled(
            format!("  Active Downloads: {active_downloads} running"),
            t.warning,
        )));
    }

    detail_lines.push(Line::from(""));
    detail_lines.push(Line::from(vec![
        Span::styled("  Enter", t.accent_bold),
        Span::styled(" switch  ", t.label),
        Span::styled("e", t.accent_bold),
        Span::styled(" alias  ", t.label),
        Span::styled("a/l", t.accent_bold),
        Span::styled(" add account  ", t.label),
        Span::styled("r", t.accent_bold),
        Span::styled(" revoke  ", t.label),
        Span::styled("j/k", t.accent_bold),
        Span::styled(" navigate", t.label),
    ]));

    if !editing_alias {
        let mut lines = vec![
            Line::from(""),
            status_line,
            Line::from(""),
            detail_line("  Alias", summary.alias.as_deref().unwrap_or("—"), &t),
        ];
        lines.extend(detail_lines);
        f.render_widget(
            Paragraph::new(lines).block(block).wrap(Wrap { trim: true }),
            area,
        );
        return;
    }

    // Render the active alias editor on a dedicated single-line Rect with horizontal scrolling
    // so long/CJK inputs never wrap and the cursor stays visible and aligned with the input text.
    let inner = block.inner(area);
    f.render_widget(block, area);
    if inner.width == 0 || inner.height == 0 {
        return;
    }

    let (alias_area, rest_area) = if inner.height >= 4 {
        let chunks = Layout::vertical([
            Constraint::Length(3),
            Constraint::Length(1),
            Constraint::Min(0),
        ])
        .split(inner);
        f.render_widget(
            Paragraph::new(vec![Line::from(""), status_line, Line::from("")]),
            chunks[0],
        );
        (chunks[1], Some(chunks[2]))
    } else {
        (Rect::new(inner.x, inner.y, inner.width, 1), None)
    };

    const ALIAS_EDIT_LABEL: &str = "  Alias: ";
    let prefix_width = ALIAS_EDIT_LABEL.len() + 1; // "  Alias: ["
    let avail_w = (alias_area.width as usize).saturating_sub(prefix_width + 1); // reserve ']'
    let scroll = if avail_w > 0 {
        app.alias_edit_input.visual_scroll(avail_w)
    } else {
        0
    };
    let vis = slice_from_display_col(app.alias_edit_input.value(), scroll);
    let alias_line = Line::from(vec![
        Span::styled(ALIAS_EDIT_LABEL, t.border_active),
        Span::styled(format!("[{vis}]"), t.input_active),
    ]);
    f.render_widget(Paragraph::new(alias_line), alias_area);

    let rel_cursor = app.alias_edit_input.visual_cursor().saturating_sub(scroll);
    let cx = alias_area
        .x
        .saturating_add(prefix_width as u16)
        .saturating_add(rel_cursor as u16)
        .min(alias_area.x + alias_area.width.saturating_sub(1));
    f.set_cursor_position((cx, alias_area.y));

    if let Some(rest) = rest_area
        && rest.height > 0
    {
        f.render_widget(Paragraph::new(detail_lines).wrap(Wrap { trim: true }), rest);
    }
}

fn render_login_form(f: &mut Frame, app: &App_, area: Rect) {
    let t = app.theme;
    let email_active = app.input_mode == InputMode::LoginEmail;
    let pass_active = app.input_mode == InputMode::LoginPassword;
    let auth_code_active = app.input_mode == InputMode::LoginAuthCode;
    let has_saved_accounts = !app.accounts.is_empty();

    let chunks = Layout::vertical([
        Constraint::Length(1),
        Constraint::Length(1),
        Constraint::Length(2),
        Constraint::Length(1),
        Constraint::Length(2),
        Constraint::Length(1),
        Constraint::Length(2),
        Constraint::Length(1),
        Constraint::Min(1),
    ])
    .split(area);

    let title_line = if has_saved_accounts {
        Line::from(vec![
            Span::styled("  Add / Sign In Account", t.title),
            Span::styled("  (Esc: back to account list)", t.label),
        ])
    } else {
        Line::from(Span::styled("  Login", t.title))
    };
    f.render_widget(Paragraph::new(title_line), chunks[0]);

    let email_label_style = if email_active {
        t.border_active
    } else {
        t.label
    };
    f.render_widget(
        Paragraph::new(Span::styled("  Email", email_label_style)),
        chunks[1],
    );

    let email_avail_w = (chunks[2].width as usize).saturating_sub(3);
    let email_scroll = if email_active && email_avail_w > 0 {
        app.login_email.visual_scroll(email_avail_w)
    } else {
        0
    };
    let email_text = if app.login_email.value().is_empty() && !email_active {
        Line::from(Span::styled("  your@email.com", t.input_placeholder))
    } else {
        let vis = slice_from_display_col(app.login_email.value(), email_scroll);
        Line::from(Span::styled(format!("  {vis}"), t.input_active))
    };
    let email_border = if email_active {
        t.border_active
    } else {
        t.border_dim
    };
    let email = Paragraph::new(email_text).block(
        Block::default()
            .borders(Borders::BOTTOM)
            .border_style(email_border),
    );
    f.render_widget(email, chunks[2]);

    if email_active && chunks[2].width > 0 {
        let rel_cursor = app.login_email.visual_cursor().saturating_sub(email_scroll);
        let cx = chunks[2]
            .x
            .saturating_add(2)
            .saturating_add(rel_cursor as u16)
            .min(chunks[2].x + chunks[2].width.saturating_sub(1));
        let cy = chunks[2].y;
        f.set_cursor_position((cx, cy));
    }

    let pass_label_style = if pass_active {
        t.border_active
    } else {
        t.label
    };
    f.render_widget(
        Paragraph::new(Span::styled("  Password", pass_label_style)),
        chunks[3],
    );

    let char_count = app.login_password.chars().count();
    let pass_avail_w = (chunks[4].width as usize).saturating_sub(3);
    let visible_mask_len = if pass_active && pass_avail_w > 0 {
        char_count.min(pass_avail_w)
    } else {
        char_count
    };
    let masked: String = if app.login_password.is_empty() && !pass_active {
        String::new()
    } else {
        "*".repeat(visible_mask_len)
    };
    let pass_display = if masked.is_empty() && !pass_active {
        Line::from(Span::styled("  ••••••••", t.input_placeholder))
    } else {
        Line::from(Span::styled(format!("  {masked}"), t.input_active))
    };
    let pass_border = if pass_active {
        t.border_active
    } else {
        t.border_dim
    };
    let password = Paragraph::new(pass_display).block(
        Block::default()
            .borders(Borders::BOTTOM)
            .border_style(pass_border),
    );
    f.render_widget(password, chunks[4]);

    if pass_active && chunks[4].width > 0 {
        let cx = chunks[4]
            .x
            .saturating_add(visible_mask_len as u16)
            .saturating_add(2)
            .min(chunks[4].x + chunks[4].width.saturating_sub(1));
        let cy = chunks[4].y;
        f.set_cursor_position((cx, cy));
    }

    let auth_code_label_style = if auth_code_active {
        t.border_active
    } else {
        t.label
    };
    f.render_widget(
        Paragraph::new(Span::styled(
            "  Two-factor code (optional)",
            auth_code_label_style,
        )),
        chunks[5],
    );

    let code_avail_w = (chunks[6].width as usize).saturating_sub(3);
    let code_scroll = if auth_code_active && code_avail_w > 0 {
        app.login_auth_code.visual_scroll(code_avail_w)
    } else {
        0
    };
    let auth_code_text = if app.login_auth_code.value().is_empty() && !auth_code_active {
        Line::from(Span::styled("  123456", t.input_placeholder))
    } else {
        let vis = slice_from_display_col(app.login_auth_code.value(), code_scroll);
        Line::from(Span::styled(format!("  {vis}"), t.input_active))
    };
    let auth_code_border = if auth_code_active {
        t.border_active
    } else {
        t.border_dim
    };
    let auth_code = Paragraph::new(auth_code_text).block(
        Block::default()
            .borders(Borders::BOTTOM)
            .border_style(auth_code_border),
    );
    f.render_widget(auth_code, chunks[6]);

    if auth_code_active && chunks[6].width > 0 {
        let rel_cursor = app
            .login_auth_code
            .visual_cursor()
            .saturating_sub(code_scroll);
        let cx = chunks[6]
            .x
            .saturating_add(2)
            .saturating_add(rel_cursor as u16)
            .min(chunks[6].x + chunks[6].width.saturating_sub(1));
        let cy = chunks[6].y;
        f.set_cursor_position((cx, cy));
    }

    let help = if let Some(ref err) = app.login_error {
        vec![Line::from(Span::styled(format!("  {err}"), t.error))]
    } else if email_active || pass_active || auth_code_active {
        let esc_label = if has_saved_accounts {
            "  Tab/Up/Down: field  Enter: submit  Esc: back to accounts"
        } else {
            "  Tab/Up/Down: field  Enter: submit  Esc: cancel"
        };
        vec![Line::from(Span::styled(esc_label, t.label))]
    } else if has_saved_accounts {
        vec![Line::from(Span::styled(
            "  Press a/l to edit fields, Esc to return to account list",
            t.label,
        ))]
    } else {
        vec![Line::from(Span::styled("  Press l to log in", t.label))]
    };

    f.render_widget(Paragraph::new(help), chunks[7]);

    f.render_widget(
        Paragraph::new(vec![
            Line::from(""),
            Line::from(Span::styled(
                "  Credentials are stored in the system keychain, or in plain text",
                t.label,
            )),
            Line::from(Span::styled(
                "  under ~/.ipatool/accounts/<id>/credentials.json when unavailable.",
                t.label,
            )),
        ])
        .wrap(Wrap { trim: false }),
        chunks[8],
    );
}

fn detail_line<'a>(label: &'a str, value: &'a str, theme: &Theme) -> Line<'a> {
    Line::from(vec![
        Span::styled(format!("{label}: "), theme.label),
        Span::styled(value, theme.value),
    ])
}
