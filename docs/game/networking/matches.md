# Published multiplayer games

In an installed game made with the game template, open **Esc > Multiplayer** and choose
**Create match**. Use **Copy join code** to share the invitation. The host can close
admission, replace the code or remove a player.
Creating a match hosts the game being played, where it is. Joining and leaving start a new world.

- With the same version installed, open **Esc > Multiplayer** and choose **Paste code and join**.
- In the Mirai launcher, open **Friends** and choose **Paste join code**. Review the download size,
  publisher and version. Choose **Join** if the exact version is installed, or
  **Install & join** to get it first. Joining by code needs no account or source project.
- To invite a friend, paste the host code there and choose **Invite** beside an online friend.
  The **Friends** badge counts incoming requests and live invitations. Friends previews the
  first live invitation. Choose **View match** for another one. Anyone with a live code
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
Show `status` for the current explanation and `notice` for what the clipboard refused. `copied` is
above 0 for two seconds after `Copy_Code`: let the button say it, so no other line moves the page.

```json
{"kind":"Button","text":"{Match_Menu.copied > 0 ? 'Copied' : 'Copy join code'}",
 "set":{"Match_Menu.action":"Copy_Code"}}
```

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

### Online friends

A game that hosts with an account can list the friends who are online and invite them. In a `.ui`,
`Match_Menu.action` `Refresh_Friends` asks for them, `Match_Menu.friends` has a row for each
(`handle`, `sent`) and a button in the row sets `invite`: `menu/friends.ui` of the template. In a
frame step with `session:^multiplayer.Net_Session`, ask and read the answer in a later frame.

```odin
if opened {multiplayer.friends_refresh(session)}
friends,state,online:=multiplayer.friends_online(core.ref(session))
for &friend in friends {
    if invite_row(menu,base.text_get(friend.handle[:])) {
        multiplayer.friend_invite(session,friend.user_id)
    }
}
invited,sent:=multiplayer.friend_invited(core.ref(session))
```

`friends` has at most 64 of the `online` ones, by handle, and points into the session: read it each
frame. A friend is online while their launcher is connected and they show their presence. The
invitation appears in their launcher and lasts ten minutes. `friend_invite` returns false until the
join code is Ready, while joining is closed and while the one before is `Asking`.

| `Friends_State` | Meaning |
| --- | --- |
| `Offline` | in no published match, or its invitation ended |
| `Not_Host` | joined the match of another player, who is the one that invites |
| `Guest` | hosting without an account |
| `Idle`, `Asking`, `Ready` | nothing asked yet, waiting, answered (an invitation: sent) |
| `Failed` | refused or no answer: ask again |

For a solo menu remove the multiplayer and friends imports from the `use` list, their page and its
button in `menu/shell.ui`, then delete both files. The shell needs no Odin changes.
