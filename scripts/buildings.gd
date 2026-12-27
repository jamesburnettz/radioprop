class_name Buildings
extends MeshInstance3D
## Solid buildings from map layers around where the camera looks, or where
## someone walks. Built again only when the view has moved well away, so it
## costs nothing while still. Farther out the buildings show only as shading on
## the ground (the terrain shader's building_map).

const RADIUS_M := 1500.0        ## Built this far around the focus.
const MOVE_M := 400.0           ## Rebuilt when the focus moves this far.
const MAX_BUILDINGS := 9000
const SHOW_BELOW_M := 4000.0    ## Shown while the camera is closer than this.

var source: MapLayers
var _center := Vector2.INF


func _ready() -> void:
	var look := StandardMaterial3D.new()
	look.vertex_color_use_as_albedo = true
	look.vertex_color_is_srgb = true
	look.roughness = 0.9
	look.cull_mode = BaseMaterial3D.CULL_DISABLED  # footprints come wound either way
	material_override = look
	cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF  # the map has no shadows elsewhere


## focus: world x, z looked at. reach: how far away the eye is (m).
func follow(focus: Vector2, reach: float) -> void:
	visible = source != null and reach < SHOW_BELOW_M
	if not visible or (_center.is_finite() and focus.distance_to(_center) < MOVE_M):
		return
	_center = focus
	mesh = source.building_mesh(focus, RADIUS_M, MAX_BUILDINGS)


## Forgets what was built, for new layers or a new map.
func clear(new_source: MapLayers = null) -> void:
	source = new_source
	mesh = null
	_center = Vector2.INF
	visible = false
