use anyhow::Result;
use crossterm::event::{Event as CEvent, EventStream};
use futures_util::StreamExt;

#[derive(Debug)]
pub enum Event {
    Key(crossterm::event::KeyEvent),
    Resize,
}

/// Thin async wrapper around crossterm's [`EventStream`].
///
/// Dropping `EventHandler` drops `EventStream` directly, which synchronously signals crossterm's
/// internal poll thread to stop without leaving an orphaned background task consuming stdin.
pub struct EventHandler {
    reader: EventStream,
}

impl EventHandler {
    pub fn new() -> Self {
        Self {
            reader: EventStream::new(),
        }
    }

    pub async fn next(&mut self) -> Result<Event> {
        while let Some(ev) = self.reader.next().await {
            match ev? {
                CEvent::Key(key) => return Ok(Event::Key(key)),
                CEvent::Resize(_, _) => return Ok(Event::Resize),
                _ => {}
            }
        }
        anyhow::bail!("event stream closed")
    }
}
