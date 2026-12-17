# Published multiplayer games

In an installed game made with the game template, open **Esc > Multiplayer** and choose
**Create match**. Use **Copy join code** to share the invitation. The host can close
admission, replace the code or remove a player.
Leaving starts a new solo world. Creating or joining also starts fresh.

- With the same version installed, open **Esc > Multiplayer** and choose **Paste code and join**.
- In the Mirai launcher, open **Friends** and choose **Paste join code**. Check the download size
  and expand **Publisher & version**. Choose **Join match** if the exact version is installed, or
  **Install & join** to get it first. Joining by code needs no account or source project.
- To invite a friend, paste the host code there and choose **Invite to match**.
  The **Friends** badge counts incoming requests and live invitations. The friend opens
  **View match** to see the game and version before joining. Anyone with a live code
  may join a guest match. Never share it publicly unless that is intended.

Play coordinates the connection. Peers see one another's network addresses. Gameplay uses
direct UDP. If a router or firewall prevents a connection, try a different host or a
reachable dedicated server.

## Custom pause screens

The template uses `menu/multiplayer.ui` inside the pause Switcher. Its button sets
`$page` to `Multiplayer`. The shell supplies a Back button in the widget slot, so Back,
Escape and gamepad Cancel return to pause. Solo time stays frozen and online play continues.

Bind to `Match_Menu` from the multiplayer plugin. A frame step reads requests even during pause.
Use `state` to show Unavailable, Offline, Hosting, Connecting, Connected or Disconnected.
Show `status` for the current explanation and `notice` for clipboard feedback.

| When | Set `Match_Menu.action` to |
| --- | --- |
| Offline in an installed game | `Create` or `Join_Clipboard` |
| Hosting with a Ready invite | `Toggle_Joining`, `Revoke_Code` or, while joining is open, `Copy_Code` |
| Hosting after Closed or Error | `New_Code` |
| In or leaving an installed match | `Leave` to start a fresh solo game |

During Creating and Revoking, wait for the invite state to change. The plugin clears each action
after reading it. It keeps join codes out of display fields. Only Copy writes the clipboard.

The host count `players` includes the host. A list of guests binds the populated prefix of
`peers`. Inside the list each path starts at the row, so Remove writes its own `kick` flag.

```json
{"kind":"List","bind_items":"Match_Menu.peers","bind_value":"Match_Menu.peer_count",
 "bind_key":"connection","direction":"column","children":[
   {"kind":"Button","text":"Remove {name} ({tag})","set":{"kick":true}}
 ]}
```

A game can choose to open its own menu when `Match_Menu.auto_open` becomes true on hosting
or disconnection. Acknowledge it with `"set":{"Match_Menu.auto_open":false}`. The template
leaves navigation to the player and acknowledges the flag on entry.

For a solo menu remove the multiplayer import from the `use` list, its page and its button
in `menu/shell.ui`, then delete the widget file. The shell needs no Odin changes.
