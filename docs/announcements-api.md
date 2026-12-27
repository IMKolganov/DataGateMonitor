# Announcements: API for client apps

Administrators publish announcements (Telegram bot or API). Apps show them behind a bell in the top left of the main screen.

Needs backend 1.0.3.161 or newer and SharedModels 1.0.96 (`DataGateMonitor.DataGateMonitor.Announcements`).
Per-user read marks (`isRead`, `POST .../read`) need backend 1.0.3.171 and SharedModels 1.1.1.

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
        "createdAt": "2026-12-27T16:40:00+00:00",
        "isRead": false
      }
    ]
  }
}
```

`message` is plain text and may contain line breaks. The text is shown as the administrator typed it (one language for everyone).

`isRead` is the signed-in user's read mark, shared by all of that user's devices. A service (`App`) token has no
user, so it always gets `false`. Without a token the request is rejected with `401`.

## Mark as read

```http
POST /api/announcements/read
Authorization: Bearer <user access token>
Content-Type: application/json

{ "ids": [10, 11, 12] }
```

```json
{ "success": true, "message": "Success", "data": true }
```

- The user comes from the token only.
- Safe to repeat: the first read time is kept. Unknown or withdrawn ids are ignored; an empty list does nothing.
- At most 100 ids per request, otherwise `400`. `401` without a valid token, `403` for a token without a user.
- There is no "mark as unread".

## What the app does

- Fetch on main screen open and when returning from background. There is no push.
- An item is unread when `isRead` is `false`. Show a dot or count on the bell, and when the list is opened send the
  unread ids to `POST /api/announcements/read`. If that call fails, send them again next time.
- When `isRead` is missing from the response, the backend is older than 1.0.3.171: fall back to keeping the largest
  seen `id` on the device.
- When upgrading from the device-only mark, send the ids up to the stored largest seen `id` once.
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
