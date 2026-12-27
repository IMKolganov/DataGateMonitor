# Announcements: API for client apps

Administrators publish announcements (Telegram bot or API). Apps show them behind a bell in the top left of the main screen.

Needs backend 1.0.3.161 or newer and SharedModels 1.0.96 (`DataGateMonitor.DataGateMonitor.Announcements`).

## Read (every signed-in user)

```http
GET /api/announcements?limit=20
Authorization: Bearer <user access token>
```

`limit` defaults to 20 and is capped at 50. Items come newest first.

```json
{
  "success": true,
  "data": {
    "items": [
      {
        "id": 12,
        "title": "Maintenance tonight",
        "message": "Servers restart at 23:00 UTC.\nReconnect if needed.",
        "createdAt": "2026-12-27T16:40:00+00:00"
      }
    ]
  }
}
```

`message` is plain text and may contain line breaks. The text is shown as the administrator typed it (one language for everyone).

## What the app does

- Fetch on main screen open and when returning from background. There is no push.
- Unread state is kept on the device: store the largest `id` the user has seen; items with a larger `id` are unread. Show a dot or count on the bell, and update the stored value when the list is opened.
- A withdrawn announcement simply disappears from the list, so replace the cached list on every successful fetch rather than merging.
- A backend older than 1.0.3.161 answers `404`: show an empty list, no error.

## Publish and withdraw (Admin or App role)

```http
POST /api/announcements
{ "title": "up to 200 characters", "message": "up to 4000 characters" }

DELETE /api/announcements/{id}
```

In the Telegram bot (dashboard administrators, private chat):

```
/announce Maintenance tonight
Servers restart at 23:00 UTC.

/announce_delete 12
```

The first line is the title, the rest is the text. The announcement is published immediately.
