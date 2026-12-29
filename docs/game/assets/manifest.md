# Batch imports

For mixed sources run `mirai import --project . --manifest art.json`. Each entry takes its own
import options. Paths start at the command's working directory. Folders start under `assets/`.
The batch shares a registry scan and workers. A failed import leaves the other entries running.

```json
[
  {"path":"art/sign.png","folder":"street","srgb":true},
  {"path":"art/sign_n.png","folder":"street","normal":true},
  {"path":"art/pole.fbx","folder":"street","front":"x","scale":0.01,"lods":"auto"}
]
```

Use `linear: true` for data maps. Use underscores for multiword flags such as `normal_green_down`.
