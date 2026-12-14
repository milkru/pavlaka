@tool
class_name PavlakaBaker
extends RefCounted
## Editor-side bake pipeline: collect static UV2 meshes, export to glb, bake in headless
## Blender, composite the EXR slices into a LightmapGIData, save .lmbake, assign it. No UI.

# bake.py ships in the addon, so copying addons/pavlaka/ into any project is enough.
const BAKE_SCRIPT := "res://addons/pavlaka/bake.py"

# texels per world unit at texel_scale = 1.0; chunk side px = sqrt(area) * this * texel_scale
const BASE_DENSITY := 10.0

const DEFAULTS := {
	"max_texture_size": 16384, # LightmapGI's own cap on each atlas page's dimensions
	"texel_scale": 1.0, # LightmapGI's density multiplier (higher = sharper / more texels)
	"compress": false, # VRAM-compress pages (smaller, POT-rounded) vs lossless exact-fit
	"use_gpu": true,   # render the bake on GPU if available, else CPU
	"bounces": 3,      # Cycles diffuse bounces (indirect GI)
	"bake_margin": 16, # px the bake is dilated past each UV island edge
	"indirect_clamp": 0.0, # Cycles indirect sample clamp (0 = off); kills fireflies
	"denoise": true,   # OIDN denoise each page
	"quality": 1, # LightmapGI BakeQuality: 0 Low, 1 Medium, 2 High, 3 Ultra
	"environment_mode": 1, # SCENE
	"environment_custom_sky": null,
	"environment_custom_color": Color(0.2, 0.2, 0.2),
	"environment_custom_energy": 1.0,
}

# a light group keeps its light in tiles of PavlakaLightGroups.TILE texels square, where it could show:
# where GROUP_VISIBLE (irradiance) divided by the group's highest energy (at least 1) is reached.
# That energy is the largest of its members' metadata "light_group_max"; a member without it
# counts as GROUP_MAX (a little over twice as baked)
const GROUP_VISIBLE := 0.001
const GROUP_MAX := 2.1


class Target:
	var node: MeshInstance3D
	var path: NodePath  # relative to the LightmapGI node
	var name: String    # the node's name (may collide with other nodes; display only)
	var key: String     # unique per-target id; used as the export/bake/atlas identifier


## Bake `lm`'s scene to `save_path` (.lmbake; page EXRs go beside it). Returns OK or an error.
## `cancelled` is an optional [bool]: set cancelled[0] = true to abort (returns ERR_SKIP).
## A BlenderLightmapGI's light groups stop while it bakes (the preview shows the main bake alone)
## and start again after, whatever the outcome. A bake that fails gives the node its light data
## from before back (the preview's layout doesn't fit its light groups).
static func bake(root: Node3D, lm: LightmapGI, blender_path: String, save_path: String, opts: Dictionary = {}, cancelled: Array = []) -> int:
	var gi := lm as BlenderLightmapGI
	var orig_data: LightmapGIData = lm.light_data
	var orig_bounds: AABB = gi.baked_bounds if gi else AABB()
	if gi:
		gi.stop_light_groups()
		gi.baking = true
	var err: int = await _bake(root, lm, blender_path, save_path, opts, cancelled)
	if not is_instance_valid(lm):
		return err
	if err != OK and lm.light_data != orig_data:
		if orig_data != null:
			_assign_data(lm, orig_data, orig_bounds)
		else:
			lm.light_data = null
	if gi:
		gi.baking = false
		gi.restart_light_groups()
	return err


static func _bake(root: Node3D, lm: LightmapGI, blender_path: String, save_path: String, opts: Dictionary, cancelled: Array) -> int:
	var cfg := DEFAULTS.duplicate()
	cfg.merge(opts, true)

	if blender_path.is_empty() or not FileAccess.file_exists(blender_path):
		push_error("pavlaka: Blender executable not found: '%s'" % blender_path)
		return ERR_FILE_NOT_FOUND

	var bake_start := Time.get_ticks_msec()

	# 1. collect static meshes that carry a UV2 (the lightmap UV Godot owns)
	var targets: Array[Target] = []
	_collect(root, lm, targets)
	if targets.is_empty():
		push_error("pavlaka: no static MeshInstance3D with UV2 found under '%s'" % root.name)
		return ERR_INVALID_DATA
	print("pavlaka: %d lightmap target(s): %s" % [targets.size(),
		targets.map(func(t): return t.name)])

	# 2. pack the atlas before baking, so each mesh bakes at its exact chunk size (see _pack_pages)
	var max_tex := int(cfg["max_texture_size"])
	var pack := _pack_pages(targets, max_tex, float(cfg["texel_scale"]))
	var page_dims: Array = pack["page_dims"] # Vector2i per page
	var n_pages: int = page_dims.size()
	var placements: Array = pack["placements"] # {page, rect}, aligned with `targets`
	if n_pages == 0:
		push_error("pavlaka: targets have zero surface area; nothing to bake")
		return ERR_INVALID_DATA
	for nm in pack["fallbacks"]:
		push_warning(("pavlaka: mesh '%s' is too large to fit a %dpx page at texel_scale %.3f; "
			+ "its lightmap was shrunk to fit (lower density there). Split the mesh, raise "
			+ "Max Texture Size, or lower texel_scale.") % [nm, max_tex, float(cfg["texel_scale"])])
	if n_pages > 8:
		push_warning("pavlaka: bake uses %d atlas pages — lower texel_scale for fewer pages if VRAM is a concern" % n_pages)
	# index by unique key (node names can collide on duplicated meshes) so results map back
	var place_by_key := {}
	var size_by_key := {}
	var target_by_key := {}
	for i in targets.size():
		var k: String = targets[i].key
		place_by_key[k] = placements[i]
		size_by_key[k] = (placements[i]["rect"] as Rect2i).size.x # chunks are square
		target_by_key[k] = targets[i]

	# 3. export geometry + lights to a temp glb. Build a fresh world-space copy tree, not
	# duplicate() (it breaks on CSG nodes and drops lights); this also skips hidden nodes.
	var work := "user://pavlaka_tmp"
	DirAccess.make_dir_recursive_absolute(work)
	var work_abs := ProjectSettings.globalize_path(work)
	_clear_work(work_abs) # nothing a previous bake left (results, slices, markers) is read as this one's
	var glb_abs := work_abs.path_join("scene.glb")
	var lights: Array = [] # filled with each exported light's {name, energy, color, group}
	# emissive surfaces, rebuilt in Blender because the glb round-trip drops emission textures
	var emissive: Array = []
	# light groups: name -> {lights: [path from lm], surfaces: [[path from lm, surface]]}
	var members := {}
	# glass that lets light through (metadata "lightmap_transmission"), rebuilt in Blender as glass
	var glass: Array = []
	var export_root := _build_export_scene(root, lm, targets, work_abs, lights, emissive, members, glass)
	var group_names := PackedStringArray(members.keys())
	group_names.sort()
	var thresholds: Array = []
	for g in group_names:
		thresholds.append(GROUP_VISIBLE / maxf(1.0, members[g]["max"]))
	if not group_names.is_empty():
		print("pavlaka: %d light group(s): %s" % [group_names.size(), ", ".join(group_names)])
	if lights.is_empty():
		print("pavlaka: no Static lights found — baking ambient only. Set a light's Bake Mode to Static to include it in the bake.")
	var doc := GLTFDocument.new()
	var state := GLTFState.new()
	var err := doc.append_from_scene(export_root, state)
	if err == OK:
		err = doc.write_to_filesystem(state, glb_abs)
	export_root.free()
	if err != OK:
		push_error("pavlaka: glTF export failed: %s (err %d)" % [error_string(err), err])
		return err

	# 4. run Blender headless. Intermediates go to the temp work dir; final pages + .lmbake go
	# beside save_path.
	var out_dir := save_path.get_base_dir()
	var base_name := save_path.get_file().get_basename()
	# a brand-new output folder needs a full scan (not reimport_files) to import the pages
	var dir_was_new := not DirAccess.dir_exists_absolute(out_dir)
	DirAccess.make_dir_recursive_absolute(out_dir)
	var env: Dictionary = await _resolve_environment(root, cfg)
	if env.has("error"):
		push_error("pavlaka: %s" % env["error"])
		return ERR_UNAVAILABLE
	var params := {
		"sizes": size_by_key, # per-mesh square chunk size in px, keyed by unique export name
		"samples": _samples_for_quality(int(cfg["quality"])),
		"use_gpu": cfg["use_gpu"],
		"bounces": cfg["bounces"],
		"bake_margin": cfg["bake_margin"],
		"indirect_clamp": cfg["indirect_clamp"],
		"denoise": cfg["denoise"],
		"lights": lights,
		"emissive": emissive,
		"glass": glass,
		"sky_panorama": env["sky_panorama"],
		"sky_energy": env.get("sky_energy", 1.0),
		"sky_rotation": env.get("sky_rotation", [0.0, 0.0, 0.0]),
		"ambient_color": env["ambient_color"],
		"ambient_energy": env["ambient_energy"],
		"groups": group_names,
		"group_tile": PavlakaLightGroups.TILE,
		"group_thresholds": thresholds,
	}
	var params_path := work + "/params.json"
	var pf := FileAccess.open(params_path, FileAccess.WRITE)
	pf.store_string(JSON.stringify(params))
	pf.close()
	var args := PackedStringArray([
		"--background", "--python", ProjectSettings.globalize_path(BAKE_SCRIPT), "--",
		glb_abs, work_abs, ProjectSettings.globalize_path(params_path),
	])
	# atlas page images, prepared up front so finished meshes stream into a live preview
	var page_imgs: Array = []
	for i in n_pages:
		var d: Vector2i = page_dims[i]
		page_imgs.append(Image.create(d.x, d.y, false, Image.FORMAT_RGBAF))
	var bounds := _world_aabb(targets)
	var composited := {} # mesh name -> true (already blitted into page_imgs)

	# run Blender non-blocking, polling each frame so the editor stays responsive (logs to bake.log)
	print("pavlaka: running Blender...")
	var pid := OS.create_process(blender_path, args)
	if pid <= 0:
		push_error("pavlaka: failed to launch Blender at '%s'" % blender_path)
		return ERR_CANT_CREATE
	while OS.is_process_running(pid):
		if not cancelled.is_empty() and cancelled[0]:
			OS.kill(pid)
			print("pavlaka: bake cancelled") # bake() gives the node its light data from before back
			return ERR_SKIP
		# stream each finished mesh into the live preview the moment its marker appears
		var streamed := false
		for done in _read_done_markers(work_abs, composited):
			var k: String = done["name"] # bake.py names objects by the unique key
			if _blit_mesh(page_imgs, place_by_key, work_abs, k, done["file"]):
				composited[k] = true
				streamed = true
				var disp: String = target_by_key[k].name if target_by_key.has(k) else k
				print("pavlaka: baked %d/%d  %s" % [composited.size(), targets.size(), disp])
		if streamed:
			var prev := _make_data(_preview_texes(page_imgs), place_by_key, page_dims,
				composited.keys(), target_by_key, bounds, 1.0)
			_assign_data(lm, prev, bounds)
		await Engine.get_main_loop().process_frame

	# 5. read bake metadata; only dump bake.log to the console if something went wrong
	var exit_code := OS.get_process_exit_code(pid)
	var meta_str := FileAccess.get_file_as_string(work + "/baked.json")
	if exit_code != 0 or meta_str.is_empty():
		_dump_blender_log(work_abs)
		push_error("pavlaka: Blender exited with code %d%s (see Blender log above)"
			% [exit_code, " and wrote no result" if meta_str.is_empty() else ""])
		return ERR_FILE_CANT_READ
	var meta: Dictionary = JSON.parse_string(meta_str)
	var baked_meshes: Array = meta.get("meshes", [])
	var bake_errors: Array = meta.get("errors", [])
	if baked_meshes.is_empty():
		_dump_blender_log(work_abs)
		push_error("pavlaka: Blender bake produced no lightmaps (see Blender log above). Errors: %s"
			% ("; ".join(PackedStringArray(bake_errors)) if not bake_errors.is_empty() else "none reported"))
		return FAILED
	if not bake_errors.is_empty():
		push_warning("pavlaka: Blender reported %d bake error(s):" % bake_errors.size())
		for e in bake_errors:
			push_warning("pavlaka:   %s" % e)
		_dump_blender_log(work_abs) # full Blender output (version, device, tracebacks) for bug reports

	# 6. blit any meshes not already streamed in during the bake (last marker can land at exit)
	for m in baked_meshes:
		var k: String = m["name"] # the unique key bake.py named the object by
		if composited.has(k):
			continue
		if not place_by_key.has(k):
			push_warning("pavlaka: baked mesh '%s' not in packing; skipped" % k)
			continue
		if not _blit_mesh(page_imgs, place_by_key, work_abs, k, m["file"]):
			push_error("pavlaka: failed to read baked slice %s" % m["file"])
			return ERR_FILE_CANT_READ
		composited[k] = true
		var disp: String = target_by_key[k].name if target_by_key.has(k) else k
		print("pavlaka: baked %d/%d  %s" % [composited.size(), targets.size(), disp])

	# 7. save + import each page as a CompressedTexture2DArray. Prefer update_file + reimport_files
	# (no project-wide rescan that'd reload addon scripts mid-bake); fall back to scan for new dirs.
	var efs := EditorInterface.get_resource_filesystem()
	var page_paths := PackedStringArray()
	for i in n_pages:
		var pp := out_dir.path_join("%s_%d.exr" % [base_name, i])
		if (page_imgs[i] as Image).save_exr(pp) != OK:
			push_error("pavlaka: failed to save lightmap page %s" % pp)
			return ERR_CANT_CREATE
		_write_exr_import(pp, bool(cfg["compress"]))
		efs.update_file(pp)
		page_paths.append(pp)
	var page_texes: Array = []
	# tracked folder: reimport_files imports synchronously. New folder isn't tracked, so scan below.
	if not dir_was_new:
		efs.reimport_files(page_paths)
		page_texes = _load_pages(page_paths)
	if page_texes.is_empty():
		# new/unknown folder: rescan so the EditorFileSystem discovers and imports the pages
		var scanned := [false]
		var on_changed := func(): scanned[0] = true
		efs.filesystem_changed.connect(on_changed)
		efs.scan()
		var frames := 0
		while not scanned[0] and frames < 1800:
			await Engine.get_main_loop().process_frame
			frames += 1
		if efs.filesystem_changed.is_connected(on_changed):
			efs.filesystem_changed.disconnect(on_changed)
		page_texes = _load_pages(page_paths)
		if page_texes.is_empty():
			push_error("pavlaka: failed to import baked lightmap pages (see Output)")
			return ERR_FILE_CANT_READ

	# 8. build the final LightmapGIData from the imported pages (replaces the live preview).
	var final_keys: Array = baked_meshes.map(func(m): return m["name"])
	var data := _make_data(page_texes, place_by_key, page_dims, final_keys, target_by_key, bounds,
		float(meta.get("baked_exposure", 1.0)))

	# 9. the light groups: their lit tiles packed into one texture, and where each goes
	var groups: PavlakaLightGroups = null
	if not group_names.is_empty():
		groups = _make_groups(group_names, members, meta.get("groups", []), place_by_key, work_abs,
			out_dir.path_join("%s_groups.exr" % base_name), page_dims[0])
		if groups == null:
			return ERR_FILE_CANT_READ
		err = ResourceSaver.save(groups, out_dir.path_join("%s_groups.res" % base_name))
		if err != OK:
			push_error("pavlaka: saving the light groups failed: %s" % error_string(err))
			return err
		groups.take_over_path(out_dir.path_join("%s_groups.res" % base_name))
	# no light groups: the files of earlier ones stay (a saved scene may still refer to them)

	# 10. save .lmbake (to the chosen save_path) and assign
	var lmbake := save_path
	err = ResourceSaver.save(data, lmbake)
	if err != OK:
		push_error("pavlaka: saving .lmbake failed: %s (err %d): %s" % [error_string(err), err, lmbake])
		return err
	# link the resource to its file so the scene references .lmbake externally, not inline
	data.take_over_path(lmbake)
	efs.update_file(lmbake) # let the editor track the new .lmbake file
	if lm is BlenderLightmapGI:
		(lm as BlenderLightmapGI).light_groups = groups
	_assign_data(lm, data, bounds) # replaces the live preview with the final imported result
	# drop pages from a denser previous bake. Done last; deleting mid-import corrupts the scan.
	_cleanup_stale_pages(out_dir, base_name, n_pages)
	var secs := (Time.get_ticks_msec() - bake_start) / 1000
	var took := ("%d m %d s" % [secs / 60, secs % 60]) if secs >= 60 else ("%d s" % secs)
	var dims_str := ", ".join((page_dims as Array).map(func(d): return "%dx%d" % [d.x, d.y]))
	var groups_str := ""
	if groups:
		@warning_ignore("integer_division")
		groups_str = ", %d light group(s) in %d tiles" % [groups.group_count(), groups.parts.size() / 3]
	print("pavlaka: baked %d mesh(es) into %d page(s) [%s]%s in %s -> %s"
		% [data.get_user_count(), n_pages, dims_str, groups_str, took, lmbake])
	return OK


# Build a LightmapGIData from page textures + placements. Used for both the live preview and
# the final result. Empty probe points = no gizmo; bounds are applied via the RenderingServer.
static func _make_data(textures: Array, place_by_key: Dictionary, page_dims: Array,
		keys: Array, target_by_key: Dictionary, bounds: AABB, exposure: float) -> LightmapGIData:
	var data := LightmapGIData.new()
	data.set_lightmap_textures(textures)
	data.set_uses_spherical_harmonics(false)
	# _set_probe_data is private (no public setter exists); it's the only way to seed bounds
	# and exposure without baking probes. Watch for renames across Godot versions.
	data.call("_set_probe_data", {
		"bounds": bounds, "points": PackedVector3Array(), "sh": PackedColorArray(),
		"tetrahedra": PackedInt32Array(), "bsp": PackedInt32Array(), "interior": false,
		"baked_exposure": exposure, "lightprobe_hash": 0,
	})
	for k in keys:
		if not target_by_key.has(k) or not place_by_key.has(k):
			continue
		var t: Target = target_by_key[k]
		var pl: Dictionary = place_by_key[k]
		var r: Rect2i = pl["rect"]
		# normalize the chunk rect by its own page's dimensions (pages can differ in size)
		var d: Vector2i = page_dims[pl["page"]]
		data.add_user(t.path, Rect2(float(r.position.x) / d.x, float(r.position.y) / d.y,
			float(r.size.x) / d.x, float(r.size.y) / d.y), int(pl["page"]), -1)
	return data


# Assign a LightmapGIData to the node and re-apply real bounds (no probe point -> no gizmo).
static func _assign_data(lm: LightmapGI, data: LightmapGIData, bounds: AABB) -> void:
	lm.light_data = data
	RenderingServer.lightmap_set_probe_bounds(data.get_rid(), bounds)
	if lm is BlenderLightmapGI:
		(lm as BlenderLightmapGI).baked_bounds = bounds


# In-memory Texture2DArray per page for the live preview, skipping the reimport path.
static func _preview_texes(page_imgs: Array) -> Array:
	var texes: Array = []
	for img in page_imgs:
		var t := Texture2DArray.new()
		t.create_from_images([img])
		texes.append(t)
	return texes


# Blit one baked mesh's EXR into its atlas page. Returns false if the file can't be read.
static func _blit_mesh(page_imgs: Array, place_by_key: Dictionary, work_abs: String,
		key: String, file_name: String) -> bool:
	if not place_by_key.has(key):
		return false
	var slice := Image.load_from_file(work_abs.path_join(file_name))
	if slice == null:
		return false
	slice.convert(Image.FORMAT_RGBAF)
	var pl: Dictionary = place_by_key[key]
	var r: Rect2i = pl["rect"]
	(page_imgs[pl["page"]] as Image).blit_rect(slice, Rect2i(Vector2i.ZERO, slice.get_size()), r.position)
	return true


# Read .done markers (written by bake.py after each mesh) whose mesh isn't composited yet.
static func _read_done_markers(work_abs: String, composited: Dictionary) -> Array:
	var out: Array = []
	var dir := DirAccess.open(work_abs)
	if dir == null:
		return out
	dir.list_dir_begin()
	var f := dir.get_next()
	while f != "":
		if f.ends_with(".done"):
			var j = JSON.parse_string(FileAccess.get_file_as_string(work_abs.path_join(f)))
			if j is Dictionary and j.has("name") and j.has("file") and not composited.has(j["name"]):
				out.append(j)
		f = dir.get_next()
	dir.list_dir_end()
	return out


# Delete every file a previous bake left in the temp dir.
static func _clear_work(work_abs: String) -> void:
	var dir := DirAccess.open(work_abs)
	if dir == null:
		return
	for f in dir.get_files():
		dir.remove(f)


static func _dump_blender_log(out_dir: String) -> void:
	var log_txt := FileAccess.get_file_as_string(out_dir.path_join("bake.log"))
	if not log_txt.is_empty():
		print("pavlaka: --- Blender log ---\n%s\npavlaka: --- end ---" % log_txt)


# Load each page fresh from disk. Returns [] if any isn't importable yet (caller then scans).
static func _load_pages(paths: PackedStringArray) -> Array:
	var texes: Array = []
	for p in paths:
		var tex := ResourceLoader.load(p, "", ResourceLoader.CACHE_MODE_IGNORE)
		if tex == null:
			return []
		texes.append(tex)
	return texes


# Remove page EXRs (+ .import) past n_pages, left by a denser previous bake.
static func _cleanup_stale_pages(out_dir: String, base_name: String, n_pages: int) -> void:
	var stale := PackedStringArray()
	var i := n_pages
	while FileAccess.file_exists(out_dir.path_join("%s_%d.exr" % [base_name, i])):
		stale.append(out_dir.path_join("%s_%d.exr" % [base_name, i]))
		i += 1
	for p in stale:
		DirAccess.remove_absolute(ProjectSettings.globalize_path(p))
		DirAccess.remove_absolute(ProjectSettings.globalize_path(p + ".import"))


static func _collect(node: Node, lm: LightmapGI, out: Array[Target]) -> void:
	if node is MeshInstance3D:
		var mi := node as MeshInstance3D
		if _bakes(mi) and not mi.has_meta("lightmap_transmission"):  # glass gets no lightmap
			var t := Target.new()
			t.node = mi
			t.path = lm.get_path_to(mi)
			t.name = mi.name
			t.key = "lm%d" % out.size() # unique even when node names collide (duplicated meshes)
			out.append(t)
	for c in node.get_children():
		_collect(c, lm, out)


# Build a flat world-space export scene of the meshes that bake (_bakes) + static lights. Each
# mesh copy is named by a unique key so results map back despite name collisions.
# `out_lights` gets each light's {name (key), energy, color}; `out_emissive` gets each
# emissive surface's {object, surface, color, energy, op, texture} (texture saved into work_abs);
# `out_glass` each glass mesh's {object, transmission, ior} (_export_glass).
static func _build_export_scene(root: Node, lm: Node, targets: Array[Target], work_abs: String,
		out_lights: Array, out_emissive: Array, members: Dictionary, out_glass: Array) -> Node3D:
	var node_to_key := {}
	for t in targets:
		node_to_key[t.node] = t.key
	var export_root := Node3D.new()
	export_root.name = root.name
	_gather_into(root, lm, export_root, node_to_key, work_abs, out_lights, out_emissive, members, out_glass)
	return export_root


# A light group's entry in `members`, made on first use; `node` (a member) may raise its highest
# energy (metadata "light_group_max").
static func _member(members: Dictionary, group: String, node: Node) -> Dictionary:
	if not members.has(group):
		members[group] = {"lights": [], "surfaces": [], "max": 0.0}
	members[group]["max"] = maxf(members[group]["max"], float(node.get_meta("light_group_max", GROUP_MAX)))
	return members[group]


# Resolve the Environment mode into bake params: a sky panorama path (and the energy Blender gives
# it) or flat ambient color+energy; {"error": ...} when the sky can't be had. A PanoramaSkyMaterial
# sky is read from its image; any other sky or background is drawn, which a headless editor can't.
static func _resolve_environment(root: Node, cfg: Dictionary) -> Dictionary:
	var none := {"sky_panorama": "", "ambient_color": [0.0, 0.0, 0.0], "ambient_energy": 0.0}
	match int(cfg["environment_mode"]):
		1: # SCENE: bake the scene's WorldEnvironment (sky or background)
			var e := _find_environment(root)
			if e != null:
				var p := ""
				var energy := 1.0
				var sky := e.sky if e.background_mode == Environment.BG_SKY else null
				if sky != null and sky.sky_material is PanoramaSkyMaterial:
					p = _read_panorama(sky.sky_material)
					energy = e.background_energy_multiplier * (sky.sky_material as PanoramaSkyMaterial).energy_multiplier
				elif _headless():
					return {"error": "the scene's environment is drawn to bake it, and a headless editor draws nothing: use a PanoramaSkyMaterial sky, or bake in an editor with a window"}
				else:
					if sky != null:
						await _draw_sky_once(sky)
					p = _bake_env_panorama(e)
				if p != "":
					# the panorama bakes unrotated, so pass sky_rotation (in Blender's frame) to apply there
					var rot := _sky_blender_euler(e.sky_rotation)
					return {"sky_panorama": p, "sky_energy": energy, "ambient_color": [0.0, 0.0, 0.0],
						"ambient_energy": 0.0, "sky_rotation": [rot.x, rot.y, rot.z]}
			return none
		2: # CUSTOM_SKY: bake the given Sky resource
			var sky: Sky = cfg["environment_custom_sky"]
			if sky != null:
				var p := ""
				var energy := 1.0
				if sky.sky_material is PanoramaSkyMaterial:
					p = _read_panorama(sky.sky_material)
					energy = float(cfg["environment_custom_energy"]) * (sky.sky_material as PanoramaSkyMaterial).energy_multiplier
				elif _headless():
					return {"error": "the custom sky is drawn to bake it, and a headless editor draws nothing: use a PanoramaSkyMaterial sky, or bake in an editor with a window"}
				else:
					await _draw_sky_once(sky)
					p = _bake_sky_resource(sky, float(cfg["environment_custom_energy"]))
				if p != "":
					return {"sky_panorama": p, "sky_energy": energy, "ambient_color": [0.0, 0.0, 0.0], "ambient_energy": 0.0}
			return none
		3: # CUSTOM_COLOR: flat ambient
			var lin: Color = (cfg["environment_custom_color"] as Color).srgb_to_linear()
			return {"sky_panorama": "", "ambient_color": [lin.r, lin.g, lin.b], "ambient_energy": float(cfg["environment_custom_energy"])}
	return none # DISABLED


# Convert Godot's sky_rotation (Y-up euler) to Blender's Mapping rotation (Z-up XYZ): conjugate
# by the Y-up->Z-up axis swap, then add SKY_FORWARD_OFFSET to align the equirect forward.
# If the sky looks rotated/mirrored, adjust here (flip the offset's sign or use r.inverse()).
const SKY_FORWARD_OFFSET := PI / 2.0 # about Blender up (Z); 90° counter-clockwise looking top-down
static func _sky_blender_euler(godot_euler: Vector3) -> Vector3:
	var r := Basis.from_euler(godot_euler)
	var s := Basis(Vector3(1, 0, 0), Vector3(0, 0, 1), Vector3(0, -1, 0)) # -90° about X
	var offset := Basis.from_euler(Vector3(0.0, 0.0, SKY_FORWARD_OFFSET))
	return (offset * (s * r * s.inverse())).get_euler(EULER_ORDER_XYZ)


# Godot fills a sky's radiance, which the panorama bakes below copy, only while a camera renders
# that sky (SkyRD::update_radiance_buffers). Render it once in a tiny off-screen viewport first,
# or a sky no camera has shown yet (a LightmapGI's custom sky, or a scene's sky before the scene
# is drawn) bakes black.
static func _draw_sky_once(sky: Sky) -> void:
	var vp := SubViewport.new()
	vp.size = Vector2i(8, 8)
	vp.own_world_3d = true
	vp.render_target_update_mode = SubViewport.UPDATE_ONCE
	var env := Environment.new()
	env.background_mode = Environment.BG_SKY
	env.sky = sky
	var cam := Camera3D.new()
	cam.environment = env
	vp.add_child(cam)
	(Engine.get_main_loop() as SceneTree).root.add_child(vp)
	await RenderingServer.frame_post_draw
	vp.queue_free()


static func _bake_env_panorama(env: Environment) -> String:
	var img := RenderingServer.environment_bake_panorama(env.get_rid(), false, Vector2i(256, 128))
	return _save_panorama(img)


static func _bake_sky_resource(sky: Sky, energy: float) -> String:
	var img := RenderingServer.sky_bake_panorama(sky.get_rid(), energy, false, Vector2i(256, 128))
	return _save_panorama(img)


# A headless editor never draws a frame (nothing to draw with), so a sky can't be drawn there.
static func _headless() -> bool:
	return DisplayServer.get_name() == "headless"


# A panorama sky's image, read without drawing, at its own size, its energy left to Blender. Laid
# out as the drawn bake gives it (sky_bake_panorama mirrors a panorama left to right), so both turn
# the same in Blender. Float images stay linear (EXR); others are sRGB, as the sky's shader reads
# them (source_color), and go as PNG: Blender makes them linear in float (8-bit linear would crush
# the dark tones). "" if it has no image.
static func _read_panorama(material: PanoramaSkyMaterial) -> String:
	var tex := material.panorama
	var img := tex.get_image() if tex != null else null
	if img == null or img.is_empty():
		return ""
	img = img.duplicate()
	if img.is_compressed():
		img.decompress()
	img.flip_x()
	if img.get_format() >= Image.FORMAT_RF and img.get_format() <= Image.FORMAT_RGBE9995:
		img.convert(Image.FORMAT_RGBAF)
		return _save_panorama(img)
	img.convert(Image.FORMAT_RGB8)
	return _save_panorama(img, "png")


static func _save_panorama(img: Image, ext := "exr") -> String:
	if img == null or img.is_empty():
		return ""
	var rel := "user://pavlaka_tmp/sky." + ext
	if (img.save_png(rel) if ext == "png" else img.save_exr(rel)) != OK:
		push_warning("pavlaka: failed to save sky panorama; using no ambient")
		return ""
	return ProjectSettings.globalize_path(rel)


static func _find_environment(node: Node) -> Environment:
	if node is WorldEnvironment and (node as WorldEnvironment).environment != null:
		return (node as WorldEnvironment).environment
	for c in node.get_children():
		var e := _find_environment(c)
		if e != null:
			return e
	return null


static func _gather_into(node: Node, lm: Node, export_root: Node3D, node_to_key: Dictionary, work_abs: String,
		out_lights: Array, out_emissive: Array, members: Dictionary, out_glass: Array) -> void:
	for c in node.get_children():
		if c is MeshInstance3D and (c as MeshInstance3D).is_visible_in_tree() and c.has_meta("lightmap_transmission"):
			_export_glass(c as MeshInstance3D, export_root, out_glass)
		elif c is MeshInstance3D and _bakes(c as MeshInstance3D):
			var mi := c as MeshInstance3D
			var copy := MeshInstance3D.new()
			copy.name = node_to_key[mi] # its unique key, so glTF never renames it
			copy.mesh = mi.mesh
			copy.transform = mi.global_transform
			# carry each surface's effective material so Blender bakes the real albedo/emission
			var group := str(mi.get_meta("light_group", ""))
			# the light its emission casts, if set apart from how bright it is drawn
			var bake_energy: float = float(mi.get_meta("lightmap_emission_energy", -1.0))
			for s in mi.mesh.get_surface_count():
				var m := mi.get_active_material(s)
				if m != null:
					copy.set_surface_override_material(s, m)
					if _collect_emission(m, copy.name, s, work_abs, out_emissive, group, bake_energy) and group != "":
						_member(members, group, mi)["surfaces"].append([lm.get_path_to(mi), s])
			export_root.add_child(copy)
			copy.owner = export_root
		elif c is Light3D and (c as Light3D).is_visible_in_tree() and (c as Light3D).light_bake_mode == Light3D.BAKE_STATIC:
			var src := c as Light3D
			var lcopy: Light3D = src.duplicate()
			# unique key (not node name, which collides on duplicated lights) so bake.py can match it
			var key := "lgt_%d" % src.get_instance_id()
			lcopy.name = key
			lcopy.transform = src.global_transform
			export_root.add_child(lcopy)
			lcopy.owner = export_root
			var lin := src.light_color.srgb_to_linear()
			var group := str(src.get_meta("light_group", ""))
			if group != "":
				_member(members, group, src)["lights"].append(lm.get_path_to(src))
			var info := {"name": key, "energy": src.light_energy, "color": [lin.r, lin.g, lin.b], "group": group}
			# what Cycles needs to light as Godot draws: falloff, range, cone, size (bake.py set_light)
			if src is OmniLight3D:
				info.merge({"range": src.omni_range, "attenuation": src.omni_attenuation, "size": src.light_size})
			elif src is SpotLight3D:
				info.merge({"range": src.spot_range, "attenuation": src.spot_attenuation, "size": src.light_size,
					"spot_angle": src.spot_angle, "spot_angle_attenuation": src.spot_angle_attenuation})
			elif src is DirectionalLight3D:
				info["angular_distance"] = src.light_angular_distance
			out_lights.append(info)
		_gather_into(c, lm, export_root, node_to_key, work_abs, out_lights, out_emissive, members, out_glass)


# A glass mesh (metadata "lightmap_transmission") into the export scene: bake.py rebuilds it as
# glass that catches no light of its own and lets light through, tinted (apply_glass). Its metadata:
# "lightmap_transmission" (Color, linear: the light a pass through keeps) and "lightmap_ior" (its
# index of refraction, 1.5 by default).
static func _export_glass(mi: MeshInstance3D, export_root: Node3D, out: Array) -> void:
	var key := "glass%d" % out.size()
	var copy := MeshInstance3D.new()
	copy.name = key
	copy.mesh = mi.mesh
	copy.transform = mi.global_transform
	var t: Color = mi.get_meta("lightmap_transmission")
	out.append({"object": key, "transmission": [t.r, t.g, t.b], "ior": float(mi.get_meta("lightmap_ior", 1.5))})
	export_root.add_child(copy)
	copy.owner = export_root


# Record an emissive surface so bake.py can rebuild it in Blender. The glb round-trip keeps the
# emission color but drops the emission texture, so we save the texture ourselves and pass the
# color/energy/operator. Skips non-BaseMaterial3D (e.g. ShaderMaterial) and surfaces that emit
# nothing. Godot emission color is sRGB -> converted to linear for Cycles. `group`: the mesh's
# light group ("" for none). `bake_energy`: the energy to bake at, when 0 or more (the mesh's
# metadata "lightmap_emission_energy"), else the material's. Returns whether the surface emits.
static func _collect_emission(mat: Material, obj_key: String, surface: int, work_abs: String, out: Array,
		group: String = "", bake_energy: float = -1.0) -> bool:
	var bm := mat as BaseMaterial3D
	if bm == null or not bm.emission_enabled:
		return false
	var col := bm.emission.srgb_to_linear()
	var tex_name := ""
	var tex := bm.emission_texture
	if tex != null:
		var img := tex.get_image()
		if img != null:
			if img.is_compressed():
				img.decompress()
			img.convert(Image.FORMAT_RGBA8)
			tex_name = "emis_%s_%d.png" % [obj_key, surface]
			if img.save_png(work_abs.path_join(tex_name)) != OK:
				push_warning("pavlaka: couldn't save emission texture for '%s'; using emission color only" % obj_key)
				tex_name = ""
	if tex_name == "" and col.r == 0.0 and col.g == 0.0 and col.b == 0.0:
		return false # emits nothing
	out.append({
		"object": obj_key, "surface": surface,
		"color": [col.r, col.g, col.b],
		"energy": bake_energy if bake_energy >= 0.0 else bm.emission_energy_multiplier,
		"op": "add" if bm.emission_operator == BaseMaterial3D.EMISSION_OP_ADD else "multiply",
		"texture": tex_name,
		"group": group,
	})
	return true


# map LightmapGI BakeQuality (Low/Medium/High/Ultra) to Cycles samples (denoise cleans up)
static func _samples_for_quality(q: int) -> int:
	match q:
		0: return 64    # Low
		2: return 256   # High
		3: return 512   # Ultra
	return 128          # Medium (default)


# Whether a mesh takes part in the bake, as in Godot's LightmapGI (lightmap_gi.cpp,
# _find_meshes_and_lights): visible in the tree, GI mode Static, and every triangle surface with
# UV2 and normals (one at least). Others neither catch nor block light.
static func _bakes(mi: MeshInstance3D) -> bool:
	var mesh := mi.mesh
	if mesh == null or not mi.is_visible_in_tree() or mi.gi_mode != GeometryInstance3D.GI_MODE_STATIC:
		return false
	var found := false
	for s in mesh.get_surface_count():
		if mesh is ArrayMesh:
			var am := mesh as ArrayMesh
			if am.surface_get_primitive_type(s) != Mesh.PRIMITIVE_TRIANGLES:
				continue
			var need := Mesh.ARRAY_FORMAT_TEX_UV2 | Mesh.ARRAY_FORMAT_NORMAL
			if (am.surface_get_format(s) & need) != need:
				return false
		else:  # surface_get_format() is ArrayMesh-only: read the arrays
			var arrays := mesh.surface_get_arrays(s)
			for a in [Mesh.ARRAY_TEX_UV2, Mesh.ARRAY_NORMAL]:
				if arrays.size() <= a or arrays[a] == null or arrays[a].size() == 0:
					return false
		found = true
	return found


# px gutter kept between packed meshes so neighbours can't bleed into each other
const ATLAS_GUTTER := 4


# World-space surface area (so larger/scaled objects get proportionally more atlas space).
static func _world_surface_area(mi: MeshInstance3D) -> float:
	var mesh := mi.mesh
	if mesh == null:
		return 0.0
	var xform := mi.global_transform
	var area := 0.0
	for s in mesh.get_surface_count():
		var arrays := mesh.surface_get_arrays(s)
		var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		var idx = arrays[Mesh.ARRAY_INDEX] # null for a mesh without indices
		if idx != null and idx.size() >= 3:
			for i in range(0, idx.size() - 2, 3):
				area += 0.5 * (xform * verts[idx[i + 1]] - xform * verts[idx[i]]).cross(
					xform * verts[idx[i + 2]] - xform * verts[idx[i]]).length()
		elif verts.size() >= 3: # non-indexed triangles
			for i in range(0, verts.size() - 2, 3):
				area += 0.5 * (xform * verts[i + 1] - xform * verts[i]).cross(
					xform * verts[i + 2] - xform * verts[i]).length()
	return area


# Shelf-pack each mesh's square chunk (side = sqrt(world area) * BASE_DENSITY * texel_scale px)
# into pages that grow to fit but never exceed max_texture_size, opening new pages as needed.
# Oversized chunks shrink to fit. Returns { page_dims, placements (aligned with targets), fallbacks }.
static func _pack_pages(targets: Array[Target], max_texture_size: int, texel_scale: float) -> Dictionary:
	var cap := maxi(64, max_texture_size)
	var inner := maxi(1, cap - ATLAS_GUTTER) # leave a gutter so nothing touches the edge
	var density: float = BASE_DENSITY * (texel_scale if texel_scale > 0.0001 else 1.0)
	var sizes: Array[int] = []
	var fallbacks: Array[String] = []
	for t in targets:
		var s := int(maxi(8, roundi(sqrt(_world_surface_area(t.node)) * density)))
		if s > inner:
			s = inner # too big for a page: shrink to fit (lower density) instead of erroring
			fallbacks.append(t.name)
		sizes.append(s)
	# place largest chunks first (better shelf packing), first-fit across pages
	var order := range(targets.size())
	order.sort_custom(func(a, b): return sizes[a] > sizes[b])
	var pages: Array = [] # each: { "bottom": int, "shelves": Array[{y,h,x}] }
	var placements: Array = []
	placements.resize(targets.size())
	for idx in order:
		var s: int = sizes[idx]
		var cell := s + ATLAS_GUTTER
		var placed := false
		for pi in pages.size():
			var pg: Dictionary = pages[pi]
			for shelf in pg["shelves"]:
				if shelf["x"] + cell <= cap and cell <= shelf["h"]:
					placements[idx] = {"page": pi, "rect": _cell_rect(shelf["x"], shelf["y"], s)}
					shelf["x"] += cell
					placed = true
					break
			if placed:
				break
			if pg["bottom"] + cell <= cap: # open a new shelf in this page
				var y: int = pg["bottom"]
				pg["shelves"].append({"y": y, "h": cell, "x": cell})
				pg["bottom"] = y + cell
				placements[idx] = {"page": pi, "rect": _cell_rect(0, y, s)}
				placed = true
				break
		if not placed: # need a new page
			pages.append({"bottom": cell, "shelves": [{"y": 0, "h": cell, "x": cell}]})
			placements[idx] = {"page": pages.size() - 1, "rect": _cell_rect(0, 0, s)}
	# size each page to its content, rounded up to a multiple of 4, capped at the max
	var page_dims: Array = []
	page_dims.resize(pages.size())
	for pi in pages.size():
		page_dims[pi] = Vector2i(4, 4)
	for idx in placements.size():
		var pl: Dictionary = placements[idx]
		var r: Rect2i = pl["rect"]
		var pi: int = pl["page"]
		var d: Vector2i = page_dims[pi]
		page_dims[pi] = Vector2i(
			maxi(d.x, _round_up(r.position.x + r.size.x + ATLAS_GUTTER / 2, 4)),
			maxi(d.y, _round_up(r.position.y + r.size.y + ATLAS_GUTTER / 2, 4)))
	# every page the size of the largest: Godot combines the pages into one texture array (its layers
	# one size), and each mesh's UV rect is normalized by its page's size
	var biggest := Vector2i.ZERO
	for d in page_dims:
		biggest = biggest.max(d)
	biggest = biggest.min(Vector2i(cap, cap))
	for pi in page_dims.size():
		page_dims[pi] = biggest
	return {"page_dims": page_dims, "placements": placements, "fallbacks": fallbacks}


static func _round_up(v: int, mult: int) -> int:
	@warning_ignore("integer_division")
	return ((v + mult - 1) / mult) * mult


# Content rect inside a gutter-padded cell whose top-left is (cx, cy), content side s.
static func _cell_rect(cx: int, cy: int, s: int) -> Rect2i:
	@warning_ignore("integer_division")
	var h := ATLAS_GUTTER / 2
	return Rect2i(Vector2i(cx + h, cy + h), Vector2i(s, s))


static func _world_aabb(targets: Array[Target]) -> AABB:
	var box := AABB()
	var first := true
	for t in targets:
		var local := t.node.mesh.get_aabb()
		var world := t.node.global_transform * local
		if first:
			box = world
			first = false
		else:
			box = box.merge(world)
	return box.grow(0.5)



# The light groups of a bake: each group's lit tiles (baked.json "groups": per mesh, its slice
# and tiles [x, y, w, h]) packed into one texture saved at `exr_path` (always lossless: a
# compressed import is resized, which would move the tiles), and where each tile goes in the
# lightmap's pages of `page_size`. Returns null if a slice can't be read or the texture can't be saved.
static func _make_groups(names: PackedStringArray, members: Dictionary, baked: Array,
		place_by_key: Dictionary, work_abs: String, exr_path: String, page_size: Vector2i) -> PavlakaLightGroups:
	var groups := PavlakaLightGroups.new()
	groups.names = names
	groups.page_size = page_size
	for g in names:
		var m: Dictionary = members.get(g, {"lights": [], "surfaces": []})
		groups.lights.append(m["lights"])
		groups.surfaces.append(m["surfaces"])
	var count := 0
	for entry in baked:
		if place_by_key.has(entry["name"]):
			count += (entry["tiles"] as Array).size()
	if count == 0:
		return groups # nothing of theirs lit above the threshold: emission and lights scale only
	var t := PavlakaLightGroups.TILE
	var cols := ceili(sqrt(float(count)))
	var rows := ceili(float(count) / cols)
	var atlas := Image.create(cols * t, rows * t, false, Image.FORMAT_RGBAF)
	var by_cell := {} # Vector4i(page, x, y, 0) -> [w, h, [group, tile x, tile y]...]
	var k := 0
	for entry in baked:
		var key: String = entry["name"]
		if not place_by_key.has(key):
			continue
		var slice := Image.load_from_file(work_abs.path_join(entry["file"]))
		if slice == null:
			push_error("pavlaka: can't read the light group slice %s" % entry["file"])
			return null
		slice.convert(Image.FORMAT_RGBAF)
		var pl: Dictionary = place_by_key[key]
		var origin: Vector2i = (pl["rect"] as Rect2i).position
		var group := int(entry["group"])
		for tile in entry["tiles"]:
			var r := Rect2i(int(tile[0]), int(tile[1]), int(tile[2]), int(tile[3]))
			@warning_ignore("integer_division")
			var at := Vector2i((k % cols) * t, (k / cols) * t)
			atlas.blit_rect(slice, r, at)
			var cell := Vector4i(int(pl["page"]), origin.x + r.position.x, origin.y + r.position.y, 0)
			if not by_cell.has(cell):
				by_cell[cell] = [r.size.x, r.size.y]
			by_cell[cell].append([group, at.x, at.y])
			k += 1
	var cells := PackedInt32Array()
	var parts := PackedInt32Array()
	for cell: Vector4i in by_cell:
		var c: Array = by_cell[cell]
		@warning_ignore("integer_division")
		cells.append_array(PackedInt32Array([cell.x, cell.y, cell.z, c[0], c[1], parts.size() / 3, c.size() - 2]))
		for i in range(2, c.size()):
			parts.append_array(PackedInt32Array(c[i]))
	groups.cells = cells
	groups.parts = parts
	if atlas.save_exr(exr_path) != OK:
		push_error("pavlaka: failed to save the light groups' tiles %s" % exr_path)
		return null
	_write_exr_import(exr_path, false)
	var efs := EditorInterface.get_resource_filesystem()
	efs.update_file(exr_path)
	efs.reimport_files(PackedStringArray([exr_path]))
	groups.tiles = ResourceLoader.load(exr_path, "", ResourceLoader.CACHE_MODE_IGNORE)
	if groups.tiles == null:
		push_error("pavlaka: failed to import the light groups' tiles %s" % exr_path)
		return null
	return groups


# Write the page's .import preset, preserving any existing UID line so re-bakes keep stable UIDs.
# compress=false -> mode 0 (lossless, exact-fit). compress=true -> mode 2 (BC6H, ~4x less VRAM
# but POT-rounded and can band slightly).
static func _write_exr_import(exr_res_path: String, compress: bool) -> void:
	var uid_line := ""
	if FileAccess.file_exists(exr_res_path + ".import"):
		for line in FileAccess.get_file_as_string(exr_res_path + ".import").split("\n"):
			if line.begins_with("uid="):
				uid_line = "\n" + line
				break
	var f := FileAccess.open(exr_res_path + ".import", FileAccess.WRITE)
	f.store_string("""[remap]

importer="2d_array_texture"
type="CompressedTexture2DArray"%s

[params]

compress/mode=%d
compress/channel_pack=1
mipmaps/generate=false
slices/horizontal=1
slices/vertical=1
""" % [uid_line, 2 if compress else 0])
	f.close()
