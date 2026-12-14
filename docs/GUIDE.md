# `pavlaka` guide

This guide covers the full workflow, node settings, scripting, and a few things to watch out for. For the short overview and install steps, see the [README](../README.md).

## Baking a scene

The workflow is similar to the regular `LightmapGI`.

1. Add a `BlenderLightmapGI` node to your scene.
2. Make sure your static meshes have a **UV2** lightmap channel.
3. Add at least one light and set its **Bake Mode** to **Static**.
4. Select the `BlenderLightmapGI` node and press **Bake Lightmaps** in the 3D toolbar.
5. Keep the lights you baked: Godot doesn't draw a Static light's real-time light on lightmapped meshes.

For imported meshes, open the Import dock, set **Meshes > Light Baking** to **Static Lightmaps**, then reimport.

Only meshes whose **GI Mode** is **Static** and that have UV2 and normals take part in the bake, as with `LightmapGI`: other meshes neither catch light nor block it.

Only lights with **Bake Mode** set to **Static** are baked. You can also bake ambient lighting from the environment, using a scene sky or a custom color.

While baking, the toolbar shows progress and elapsed time. **Cancel** stops the Blender process directly. Each mesh updates in the viewport when Blender finishes baking it.

The first time you bake a node, `pavlaka` asks where to save the `.lmbake` file. By default, it saves next to the scene. Later bakes reuse the same path without asking.

Your materials are included in the bake. Colored surfaces cast colored bounce light, and emissive materials add light to the scene.

## After baking

Godot skips a light whose **Bake Mode** is **Static** on every mesh that uses the lightmap, so baked geometry isn't lit twice. The light still lights dynamic objects (characters, moving props) and casts their shadows. Hide a baked light only if dynamic objects shouldn't get it.

A light left on **Dynamic** isn't baked and lights everything in real time, on top of the lightmap.

## Settings

All settings live on the `BlenderLightmapGI` node.

| Setting                                       | What it does                                                                                                                     |
| --------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------- |
| `Texel Scale`                                 | Controls lightmap resolution across the scene. Higher values give sharper lightmaps but use more texture memory.                 |
| `Max Texture Size`                            | Sets the largest size of a single lightmap texture. Bigger scenes can still use more than one texture.                           |
| `Quality`                                     | Controls bake quality: Low, Medium, High, or Ultra. Higher values are cleaner but slower.                                        |
| `Bounces`                                     | Controls how many times light can bounce. Higher values give richer indirect light but bake slower. `0` means direct light only. |
| `Use Denoiser`                                | Cleans up noise in the bake. Leave it on unless you want to inspect the raw result.                                              |
| `Environment Mode`                            | Controls where ambient and sky light come from: Disabled, Scene, Custom Sky, or Custom Color.                                    |
| `Custom Sky`, `Custom Color`, `Custom Energy` | Settings used by the Custom Sky and Custom Color environment modes.                                                              |
| `use_gpu`                                     | Bakes on the GPU when enabled. Turn it off to bake on the CPU instead.                                                           |
| `bake_margin`                                 | Controls how far the bake bleeds past each UV island, in pixels. Increase it if you see dark seams.                              |
| `indirect_clamp`                              | Helps remove fireflies, which are bright speckles in noisy bakes. `0` disables it. Try around `10` if needed.                    |
| `compress_lightmaps`                          | Reduces GPU memory use by roughly 4x, with some quality loss. Off by default. With light groups the GPU also keeps two uncompressed copies of each page, so it saves little there. |

## Choosing the Blender executable

`pavlaka` looks for Blender in this order:

1. The environment variable `PAVLAKA_BLENDER`, when it names an existing file. Nothing is written to the project, so this suits projects kept in version control and machines with their own Blender in a different place.
2. The project setting `pavlaka/blender_path`.
3. If neither names a Blender when the plugin is enabled, `pavlaka` searches `PATH` and the usual install folders and writes what it finds to the project setting.

## GPU and CPU baking

`pavlaka` uses GPU baking by default because it is usually much faster.

CPU baking is slower, but it can be useful if GPU baking is unstable on your machine or if you want the most consistent result across hardware.

## Oversized meshes

If a mesh is too large to fit one lightmap page, `pavlaka` scales that mesh's lightmap down to fit and logs a warning.

This lets the bake continue instead of failing the whole scene.

## Emission that lights more than it shows

An emissive surface bakes the light its material's Emission Energy gives. To cast more (or less) light while it still looks the same, give its `MeshInstance3D` the metadata `lightmap_emission_energy`: the energy its emissive surfaces bake at. The material's own energy still draws it.

## Glass

Glass that catches no light of its own but tints the light through it (a window with its own shader, say) can still take part in the bake. Give its `MeshInstance3D` the metadata `lightmap_transmission`: a `Color`, the share of light a pass through keeps. `lightmap_ior` (optional) is its index of refraction, for the light its two faces reflect (1.5 if left out). Its GI mode and UV2 don't matter: it gets no lightmap. Light passes it in a straight line, as Godot's own lightmapper lets light through transparent surfaces; it is not bent and casts no caustics.

## Light groups

Light that changes while the game runs (a flickering flame, a light switched on) can still be baked. Put its lights and emissive meshes in a **light group**: give the node the metadata `light_group` with the group's name (a `Light3D` for its light, a `MeshInstance3D` for the light its emissive surfaces give).

`pavlaka` bakes the main lightmap without the groups, then bakes each group on its own (only its lights and emission, no sky). Light adds up, so the main lightmap plus every group at full strength is the whole light. Each group keeps only the tiles of the lightmap (16 x 16 texels) its light reaches, packed into `<name>_groups.exr` next to the `.lmbake`, with `<name>_groups.res`.

In the game, set a group's strength on the `BlenderLightmapGI`:

```gdscript
lm.set_light_group_energy("flames", 0.6)  # 1 as baked, 0 off
```

The GPU adds every group to the lightmap at its strength, and the group's emissive surfaces and lights scale with it. The editor shows every group at 1. `get_light_group_names()` lists the groups.

A group keeps only the light that could show at the highest strength you will set. Each member counts as about 2 (2.1) unless its metadata `light_group_max` says otherwise; the group takes the largest.

* Each group is another Cycles pass over the scene, so it adds about one main bake's time.
* Light groups need the Forward+ or Mobile renderer.

## Scripting

You can start a bake from an editor tool script. This is useful for batch baking or custom editor tools.

```gdscript
@tool
extends EditorScript

func _run() -> void:
    var root := EditorInterface.get_edited_scene_root()
    var lm: BlenderLightmapGI = root.find_child("BlenderLightmapGI", true, false)
    var blender := OS.get_environment("PAVLAKA_BLENDER")
    if not FileAccess.file_exists(blender):
        blender = ProjectSettings.get_setting("pavlaka/blender_path", "")

    var err: int = await PavlakaBaker.bake(
        root,
        lm,
        blender,
        "res://lightmaps/%s.lmbake" % root.name,
        lm.get_bake_opts()
    )

    print("bake result: ", err)
```

`PavlakaBaker.bake(root, lm, blender_path, save_path, opts := {}, cancelled := [])` returns `OK` or an error code.

To cancel a scripted bake, pass a one-element array and set `cancelled[0] = true` from somewhere else.

### Baking a whole scene

The plugin also bakes a scene without any dialog: it opens the scene (reloading it from disk when it is already open; a scene with unsaved changes in the editor is refused), bakes its first `BlenderLightmapGI` with the Blender `pavlaka` found, saves the `.lmbake` where the node's light data already is (else next to the scene), and saves the scene.

* **From an editor script:** `await Engine.get_meta("pavlaka_plugin").bake_scene("res://level.tscn")` returns `{ok, scene, ms, data, meshes, error}`. An empty path bakes the open scene.
* **From the command line:** `godot --editor --path <project> -- --pavlaka-bake res://level.tscn` opens the editor, bakes, saves, prints the result as one JSON line and quits. Add `--headless` to bake without a window (Blender still renders on the GPU). A headless editor draws nothing, so a sky must be a `PanoramaSkyMaterial` there: its image is read directly (in a window too). Other skies and backgrounds are drawn to bake them, which needs a window.
* **From an AI assistant:** when the [godot-ai](https://github.com/hi-godot/godot-ai) plugin is installed, `pavlaka` registers the MCP tool `pavlaka_bake` (params `{scene}`; godot-ai's `custom_manage`), which replies once the bake is done. godot-ai waits at most 2 minutes for a reply, so a longer bake replies `{running: true}` first; then `pavlaka_bake_status` tells whether it is still running and gives the last bake's result.

## Things to watch out for

* Only meshes with GI Mode Static, UV2 and normals catch or block light.
* Only Static lights are baked.
* Static lights stay on after baking: they light only dynamic objects then.
* Very high `Texel Scale`, `Quality`, or `Bounces` values can make bakes much slower.
* `bake_margin` can help with seams, but it cannot fix bad UV2 unwraps.
* `compress_lightmaps` saves memory, but can slightly reduce quality; with light groups it saves little.
