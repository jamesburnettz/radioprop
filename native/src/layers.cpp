// Map layers made by tools/map_layers.py: boundaries, named places and buildings.
#include "bind.hpp"

#include <godot_cpp/classes/file_access.hpp>
#include <godot_cpp/classes/geometry2d.hpp>
#include <godot_cpp/classes/json.hpp>
#include <godot_cpp/classes/mesh.hpp>

#include <algorithm>
#include <atomic>
#include <cstring>

namespace {

Dictionary failed(const String &message) {
	Dictionary d;
	d["error"] = message;
	return d;
}

std::atomic<int64_t> g_done{ 0 };
std::atomic<int64_t> g_total{ 0 };

// Little-endian numbers from a byte buffer. Reading past the end gives zeros and
// marks the buffer bad.
struct Reader {
	const uint8_t *p, *end;
	bool bad = false;
	Reader(const uint8_t *from, int64_t size) : p(from), end(from + size) {}
	bool need(size_t n) {
		if (bad || (size_t)(end - p) < n) {
			bad = true;
			return false;
		}
		return true;
	}
	uint64_t unsigned_of(size_t n) {
		if (!need(n)) {
			return 0;
		}
		uint64_t v = 0;
		for (size_t k = 0; k < n; k++) {
			v |= (uint64_t)p[k] << (8 * k);
		}
		p += n;
		return v;
	}
	uint8_t u8() { return (uint8_t)unsigned_of(1); }
	uint16_t u16() { return (uint16_t)unsigned_of(2); }
	uint32_t u32() { return (uint32_t)unsigned_of(4); }
	uint64_t u64() { return unsigned_of(8); }
	int16_t i16() { return (int16_t)u16(); }
	int32_t i32() { return (int32_t)u32(); }
	double f64() {
		const uint64_t bits = u64();
		double v;
		memcpy(&v, &bits, sizeof v);
		return v;
	}
	String text(size_t n) {
		if (!need(n)) {
			return String();
		}
		String s = String::utf8((const char *)p, (int64_t)n);
		p += n;
		return s;
	}
	void skip(size_t n) {
		if (need(n)) {
			p += n;
		}
	}
};

// Do two boxes of west, south, east, north overlap (edges count)?
bool overlaps(double w, double s, double e, double n, const Rect2 &box) {
	return !(e < box.position.x || w > box.position.x + box.size.x || n < box.position.y || s > box.position.y + box.size.y);
}

bool overlaps(const Rect2 &a, const Rect2 &b) {
	return overlaps(a.position.x, a.position.y, a.position.x + a.size.x, a.position.y + a.size.y, b);
}

// Liang-Barsky: cuts the segment a-b to the rectangle. False if nothing is left.
// With a_y and b_y given, they are cut to match.
bool clip_segment(Vector2 &a, Vector2 &b, const Rect2 &r, double *a_y = nullptr, double *b_y = nullptr) {
	double lo = 0.0, hi = 1.0;
	const Vector2 d = b - a;
	for (int axis = 0; axis < 2; axis++) {
		const double start = a[axis], step = d[axis];
		const double low = r.position[axis], high = r.position[axis] + r.size[axis];
		if (std::fabs(step) < 1e-12) {
			if (start < low || start > high) {
				return false;
			}
			continue;
		}
		double t1 = (low - start) / step, t2 = (high - start) / step;
		if (t1 > t2) {
			std::swap(t1, t2);
		}
		lo = maxf(lo, t1);
		hi = minf(hi, t2);
		if (lo > hi) {
			return false;
		}
	}
	const Vector2 from = a;
	a = from + d * (real_t)lo;
	b = from + d * (real_t)hi;
	if (a_y != nullptr) {
		const double ya = *a_y, yb = *b_y;
		*a_y = mix(ya, yb, lo);
		*b_y = mix(ya, yb, hi);
	}
	return true;
}

// The camera as the overlay sees it: world point to window pixel, the same
// arithmetic as Camera3D.unproject_position().
struct Screen {
	Transform3D to_view;
	Projection projection;
	Vector2 size;
	double near_z;
	Rect2 view;

	Screen(const Transform3D &camera, const Projection &p, const Vector2 &s, double grow) :
			to_view(camera.affine_inverse()), projection(p), size(s), near_z(-maxf(p.get_z_near(), 0.01) * 1.1), view(Rect2(Vector2(), s).grow((real_t)grow)) {}

	Vector2 pixel(const Vector3 &v) const {
		const Vector4 c = projection.xform(Vector4(v.x, v.y, v.z, 1.0));
		return Vector2((real_t)((c.x / c.w * 0.5 + 0.5) * size.x), (real_t)((-c.y / c.w * 0.5 + 0.5) * size.y));
	}

	// A world point on screen, if it is in front of the camera.
	bool point(const Vector3 &world, Vector2 &out) const {
		const Vector3 v = to_view.xform(world);
		if (v.z >= near_z) {
			return false;
		}
		out = pixel(v);
		return true;
	}

	// A world segment as two pixels, cut at the camera and at the window's edge.
	bool segment(const Vector3 &a, const Vector3 &b, Vector2 &out_a, Vector2 &out_b) const {
		Vector3 va = to_view.xform(a), vb = to_view.xform(b);
		if (va.z >= near_z && vb.z >= near_z) {
			return false;
		}
		if (va.z >= near_z) {
			va = va.lerp(vb, (real_t)((va.z - near_z) / (va.z - vb.z)));
		} else if (vb.z >= near_z) {
			vb = vb.lerp(va, (real_t)((vb.z - near_z) / (vb.z - va.z)));
		}
		out_a = pixel(va);
		out_b = pixel(vb);
		return clip_segment(out_a, out_b, view);
	}
};

// Even-odd rule over every ring, so holes stay holes.
template <typename Point>
bool inside_rings(const Point *points, const uint32_t *starts, uint32_t rings, double x, double z, double (*px)(const Point &), double (*pz)(const Point &)) {
	bool in = false;
	for (uint32_t r = 0; r < rings; r++) {
		const uint32_t first = starts[r], count = starts[r + 1] - first;
		for (uint32_t i = 0, j = count - 1; i < count; j = i++) {
			const double xi = px(points[first + i]), zi = pz(points[first + i]);
			const double xj = px(points[first + j]), zj = pz(points[first + j]);
			if ((zi > z) != (zj > z) && x < (xj - xi) * (z - zi) / (zj - zi) + xi) {
				in = !in;
			}
		}
	}
	return in;
}

double x_of3(const Vector3 &p) { return p.x; }
double z_of3(const Vector3 &p) { return p.z; }

double area_of(const Rect2 &r) { return (double)r.size.x * r.size.y; }

// Shade of a building's walls and roof by what it is used for.
Color use_color(uint8_t use) {
	static const Color colors[] = {
		Color(0.74, 0.72, 0.70), // unclassified
		Color(0.86, 0.78, 0.66), // residential
		Color(0.66, 0.72, 0.82), // commercial
		Color(0.70, 0.66, 0.62), // industrial
		Color(0.78, 0.74, 0.56), // agriculture
		Color(0.90, 0.70, 0.52), // education
		Color(0.80, 0.70, 0.86), // government
		Color(0.84, 0.66, 0.70), // assembly
		Color(0.64, 0.70, 0.66), // utility
	};
	return colors[use < 9 ? use : 0];
}

} // namespace

// --- Projection ----------------------------------------------------------------

// World x, z of a latitude and longitude on a map centered at lat0, lon0: the
// exact reverse of TerrainData::locate().
Vector2 MapLayers::to_world(double lat0, double lon0, double lat, double lon) {
	constexpr double E2 = 0.00669437999, A = 6378137.0;
	const double s0 = std::sin(radians(lat0));
	const double w0 = 1.0 - E2 * s0 * s0;
	const double north = A * (1.0 - E2) / (w0 * std::sqrt(w0));
	const double east = A / std::sqrt(w0);
	const double x = radians(lon - lon0) * east * std::cos(radians(lat));
	const double z = (radians(lat0) - radians(lat) - x * x * std::tan(radians(lat0)) / (2.0 * north * east)) * north;
	return Vector2((real_t)x, (real_t)z);
}

Vector2 MapLayers::world(double lat, double lon) const {
	const double x = radians(lon - lon0) * east_radius * std::cos(radians(lat));
	const double z = (radians(lat0) - radians(lat) - x * x * std::tan(radians(lat0)) / (2.0 * north_radius * east_radius)) * north_radius;
	return Vector2((real_t)x, (real_t)z);
}

// --- Loading -------------------------------------------------------------------

double MapLayers::progress() {
	const int64_t total = g_total.load();
	return total > 0 ? minf((double)g_done.load() / total, 1.0) : 0.0;
}

// Returns {"layers": MapLayers} or {"error": String}. Slow: run on a worker thread.
Dictionary MapLayers::load(const String &manifest_path, const Ref<TerrainData> &terrain) {
	g_done = 0;
	g_total = 0;
	if (terrain.is_null() || terrain->geo.is_empty()) {
		return failed("Map layers need a map made from real elevation data.");
	}
	const String text = FileAccess::get_file_as_string(manifest_path);
	if (text.is_empty()) {
		return failed(vformat("Could not read %s", manifest_path));
	}
	Ref<JSON> json;
	json.instantiate();
	if (json->parse(text) != OK || json->get_data().get_type() != Variant::DICTIONARY) {
		return failed("That file is not valid JSON.");
	}
	const Dictionary meta = json->get_data();
	if (meta.get("format", "").stringify() != "radioprop-layers") {
		return failed("That file was not made by tools/map_layers.py.");
	}
	if ((double)meta.get("version", 0.0) > 1.0) {
		return failed("These map layers were made by a newer version of RadioProp.");
	}
	const Variant entries = meta.get("layers", Variant());
	if (entries.get_type() != Variant::ARRAY) {
		return failed("The map layers file lists no layers.");
	}

	Ref<MapLayers> m;
	m.instantiate();
	m->terrain = terrain;
	m->path = manifest_path;
	m->title = meta.get("name", manifest_path.get_base_dir().get_file()).stringify();
	const Variant uses = meta.get("occupancy", Variant());
	if (uses.get_type() == Variant::ARRAY) {
		const Array list = uses;
		for (int64_t k = 0; k < list.size(); k++) {
			m->occupancy.push_back(list[k].stringify());
		}
	}
	m->lat0 = terrain->geo["lat"];
	m->lon0 = terrain->geo["lon"];
	constexpr double E2 = 0.00669437999, A = 6378137.0;
	const double s0 = std::sin(radians(m->lat0));
	const double w0 = 1.0 - E2 * s0 * s0;
	m->north_radius = A * (1.0 - E2) / (w0 * std::sqrt(w0));
	m->east_radius = A / std::sqrt(w0);

	// The map in world meters, and in degrees with a little to spare.
	const Vector2 size = terrain->size_m();
	const Rect2 world(-size * (real_t)0.5, size);
	double west = kInf, east = -kInf, south = kInf, north = -kInf;
	for (int k = 0; k <= 16; k++) {
		const double t = k / 16.0;
		const Vector2 edge[] = { Vector2(t, 0), Vector2(t, 1), Vector2(0, t), Vector2(1, t) };
		for (const Vector2 &e : edge) {
			double lat, lon;
			TerrainData::locate(m->lat0, m->lon0, world.position.x + e.x * size.x, world.position.y + e.y * size.y, lat, lon);
			west = minf(west, lon);
			east = maxf(east, lon);
			south = minf(south, lat);
			north = maxf(north, lat);
		}
	}
	const Rect2 geo_box(Vector2((real_t)(west - 0.001), (real_t)(south - 0.001)), Vector2((real_t)(east - west + 0.002), (real_t)(north - south + 0.002)));

	const Array list = entries;
	g_total = list.size();
	const String folder = manifest_path.get_base_dir();
	for (int64_t k = 0; k < list.size(); k++) {
		if (list[k].get_type() != Variant::DICTIONARY) {
			continue;
		}
		const Dictionary e = list[k];
		const String kind = e.get("kind", "").stringify();
		const String file = folder.path_join(e.get("file", "").stringify().get_file());
		if (kind == "buildings") {
			const String problem = m->read_buildings(file, geo_box, world);
			if (!problem.is_empty()) {
				return failed(problem);
			}
			g_done++;
			continue;
		}
		Layer layer;
		layer.kind = kind == "areas" ? AREAS : (kind == "lines" ? LINES : (kind == "points" ? POINTS : -1));
		if (layer.kind < 0) {
			g_done++;
			continue; // made by a newer version; leave it out
		}
		layer.id = e.get("id", "").stringify();
		layer.title = e.get("title", layer.id).stringify();
		const String color = e.get("color", "#ffffff").stringify();
		layer.color = Color::html_is_valid(color) ? Color::html(color) : Color(1, 1, 1);
		layer.shown = e.get("shown", true).booleanize();
		layer.count = (int64_t)(double)e.get("count", 0.0);
		const String problem = m->read_shapes(layer, file, geo_box, world);
		if (!problem.is_empty()) {
			return failed(problem);
		}
		if (!layer.features.empty()) {
			m->layers.push_back(std::move(layer));
		}
		g_done++;
	}
	if (!m->buildings.empty()) {
		Layer b;
		b.id = "buildings";
		b.title = "Buildings";
		b.kind = BUILDINGS;
		b.color = Color(0.85, 0.78, 0.69);
		b.count = (int64_t)m->buildings.size();
		for (int64_t k = 0; k < list.size(); k++) {
			const Dictionary e = list[k];
			if (e.get("kind", "").stringify() == "buildings") {
				b.title = e.get("title", b.title).stringify();
				b.shown = e.get("shown", true).booleanize();
				b.count = (int64_t)(double)e.get("count", 0.0);
			}
		}
		m->layers.push_back(b);
		m->index_buildings();
		m->building_grid.resize(terrain->nx * terrain->nz);
		m->building_grid.fill(0);
		const double cell = terrain->cell_m;
		m->rasterize(m->building_grid.ptrw(), terrain->nx, terrain->nz, -(terrain->nx - 1) * 0.5 * cell, -(terrain->nz - 1) * 0.5 * cell, cell, cell);
	}
	if (m->layers.empty()) {
		return failed(vformat("None of %s is on this map.", m->title));
	}
	Dictionary result;
	result["layers"] = m;
	return result;
}

// Areas, lines or points. One feature: bounding box (west, south, east, north)
// and label point as i32 1e-7 degrees, name and description as u16 length and
// UTF-8, then u16 rings, each u32 count and that many (lon, lat) i32 pairs.
String MapLayers::read_shapes(Layer &layer, const String &file, const Rect2 &geo_box, const Rect2 &world_box) {
	const PackedByteArray bytes = FileAccess::get_file_as_bytes(file);
	if (bytes.is_empty()) {
		return vformat("The map layer file %s is missing or empty.", file.get_file());
	}
	Reader r(bytes.ptr(), bytes.size());
	if (r.u32() != 0x314c5052) { // "RPL1"
		return vformat("%s is not a map layer file.", file.get_file());
	}
	const uint32_t count = r.u32();
	constexpr double TO_DEG = 1e-7;
	for (uint32_t k = 0; k < count && !r.bad; k++) {
		const double w = r.i32() * TO_DEG, s = r.i32() * TO_DEG, e = r.i32() * TO_DEG, n = r.i32() * TO_DEG;
		const double label_lon = r.i32() * TO_DEG, label_lat = r.i32() * TO_DEG;
		Feature f;
		f.name = r.text(r.u16());
		f.info = r.text(r.u16());
		const uint16_t rings = r.u16();
		if (!overlaps(w, s, e, n, geo_box)) {
			for (uint16_t q = 0; q < rings; q++) {
				r.skip((size_t)r.u32() * 8);
			}
			continue;
		}
		const size_t kept_points = layer.points.size();
		f.first = (uint32_t)layer.ring_start.size();
		f.rings = rings;
		Vector2 lo(INFINITY, INFINITY), hi(-INFINITY, -INFINITY);
		for (uint16_t q = 0; q < rings && !r.bad; q++) {
			layer.ring_start.push_back((uint32_t)layer.points.size());
			const uint32_t points = r.u32();
			if (!r.need((size_t)points * 8)) {
				break;
			}
			for (uint32_t i = 0; i < points; i++) {
				const double lon = r.i32() * TO_DEG, lat = r.i32() * TO_DEG;
				const Vector2 p = world(lat, lon);
				lo = lo.min(p);
				hi = hi.max(p);
				layer.points.push_back(Vector3(p.x, (real_t)terrain->get_height(p.x, p.y), p.y));
			}
		}
		const Vector2 spot = world(label_lat, label_lon);
		if (rings == 0) {
			lo = hi = spot;
		}
		f.box = Rect2(lo, hi - lo);
		const bool on_map = rings == 0 ? world_box.has_point(spot) : overlaps(f.box, world_box);
		if (!on_map) {
			layer.points.resize(kept_points);
			layer.ring_start.resize(f.first);
			continue;
		}
		// A label off the map, or at its very edge, goes to the middle of what is on it.
		Vector2 at = spot;
		if (!world_box.grow(-50.0).has_point(at)) {
			const Rect2 shown = f.box.intersection(world_box);
			at = shown.get_center();
		}
		f.label = Vector3(at.x, (real_t)terrain->get_height(at.x, at.y), at.y);
		layer.features.push_back(f);
	}
	layer.ring_start.push_back((uint32_t)layer.points.size());
	if (r.bad) {
		return vformat("The map layer file %s is damaged.", file.get_file());
	}
	return String();
}

// The tile index, then each tile's buildings, compressed. See tools/map_layers.py.
String MapLayers::read_buildings(const String &file, const Rect2 &geo_box, const Rect2 &world_box) {
	Ref<FileAccess> f = FileAccess::open(file, FileAccess::READ);
	if (f.is_null()) {
		return vformat("The map layer file %s is missing.", file.get_file());
	}
	const PackedByteArray head = f->get_buffer(16);
	Reader h(head.ptr(), head.size());
	if (h.u32() != 0x31425052) { // "RPB1"
		return vformat("%s is not a buildings file.", file.get_file());
	}
	const uint32_t tiles = h.u32();
	const double tile_deg = h.f64();
	if (h.bad || !(tile_deg > 0.0) || (int64_t)tiles * 32 + 16 > (int64_t)f->get_length()) {
		return vformat("The buildings file %s is damaged.", file.get_file());
	}
	const PackedByteArray index = f->get_buffer((int64_t)tiles * 32);
	struct Tile {
		uint64_t offset;
		uint32_t size, raw, count;
	};
	std::vector<Tile> wanted;
	Reader x(index.ptr(), index.size());
	for (uint32_t k = 0; k < tiles; k++) {
		const int32_t tx = x.i32(), ty = x.i32();
		Tile t;
		t.offset = x.u64();
		t.size = x.u32();
		t.raw = x.u32();
		t.count = x.u32();
		x.skip(4);
		const double w = tx * tile_deg - kTileMargin, s = ty * tile_deg - kTileMargin;
		if (overlaps(w, s, w + tile_deg + 2 * kTileMargin, s + tile_deg + 2 * kTileMargin, geo_box)) {
			wanted.push_back(t);
		}
	}
	g_total += (int64_t)wanted.size();
	constexpr double TO_DEG = 1e-6;
	for (const Tile &t : wanted) {
		f->seek(t.offset);
		const PackedByteArray raw = f->get_buffer(t.size).decompress(t.raw, FileAccess::COMPRESSION_DEFLATE);
		if (raw.size() != (int64_t)t.raw) {
			return vformat("The buildings file %s is damaged.", file.get_file());
		}
		Reader r(raw.ptr(), raw.size());
		for (uint32_t k = 0; k < t.count && !r.bad; k++) {
			Building b;
			b.count = r.u8();
			b.use = r.u8();
			b.height_dm = r.u16();
			int64_t lon = r.i32(), lat = r.i32();
			if (b.count < 3 || !r.need((size_t)(b.count - 1) * 4)) {
				r.bad = true;
				break;
			}
			b.first = (uint32_t)building_points.size();
			Vector2 lo(INFINITY, INFINITY), hi(-INFINITY, -INFINITY);
			for (int i = 0; i < b.count; i++) {
				if (i > 0) {
					lon += r.i16();
					lat += r.i16();
				}
				const Vector2 p = world(lat * TO_DEG, lon * TO_DEG);
				lo = lo.min(p);
				hi = hi.max(p);
				building_points.push_back(p);
			}
			if (overlaps(Rect2(lo, hi - lo), world_box)) {
				buildings.push_back(b);
			} else {
				building_points.resize(b.first);
			}
		}
		if (r.bad) {
			return vformat("The buildings file %s is damaged.", file.get_file());
		}
		g_done++;
	}
	return String();
}

Rect2 MapLayers::building_box(const Building &b) const {
	const Vector2 *p = building_points.data() + b.first;
	Vector2 lo = p[0], hi = p[0];
	for (int i = 1; i < b.count; i++) {
		lo = lo.min(p[i]);
		hi = hi.max(p[i]);
	}
	return Rect2(lo, hi - lo);
}

bool MapLayers::inside_building(const Building &b, double x, double z) const {
	const Vector2 *p = building_points.data() + b.first;
	bool in = false;
	for (int i = 0, j = b.count - 1; i < b.count; j = i++) {
		if ((p[i].y > z) != (p[j].y > z) && x < ((double)p[j].x - p[i].x) * (z - p[i].y) / ((double)p[j].y - p[i].y) + p[i].x) {
			in = !in;
		}
	}
	return in;
}

// Which buildings touch each square of the map.
void MapLayers::index_buildings() {
	const Vector2 size = terrain->size_m();
	buckets_x = maxi(1, (int64_t)std::ceil(size.x / bucket_m));
	buckets_z = maxi(1, (int64_t)std::ceil(size.y / bucket_m));
	const auto range = [&](const Rect2 &box, int64_t &i0, int64_t &i1, int64_t &j0, int64_t &j1) {
		i0 = clampl((int64_t)std::floor((box.position.x + size.x * 0.5) / bucket_m), 0, buckets_x - 1);
		i1 = clampl((int64_t)std::floor((box.position.x + box.size.x + size.x * 0.5) / bucket_m), 0, buckets_x - 1);
		j0 = clampl((int64_t)std::floor((box.position.y + size.y * 0.5) / bucket_m), 0, buckets_z - 1);
		j1 = clampl((int64_t)std::floor((box.position.y + box.size.y + size.y * 0.5) / bucket_m), 0, buckets_z - 1);
	};
	bucket_start.assign(buckets_x * buckets_z + 1, 0);
	for (const Building &b : buildings) {
		int64_t i0, i1, j0, j1;
		range(building_box(b), i0, i1, j0, j1);
		for (int64_t j = j0; j <= j1; j++) {
			for (int64_t i = i0; i <= i1; i++) {
				bucket_start[j * buckets_x + i + 1]++;
			}
		}
	}
	for (size_t k = 1; k < bucket_start.size(); k++) {
		bucket_start[k] += bucket_start[k - 1];
	}
	bucket_items.assign(bucket_start.back(), 0);
	std::vector<uint32_t> fill(bucket_start.begin(), bucket_start.end() - 1);
	for (size_t n = 0; n < buildings.size(); n++) {
		int64_t i0, i1, j0, j1;
		range(building_box(buildings[n]), i0, i1, j0, j1);
		for (int64_t j = j0; j <= j1; j++) {
			for (int64_t i = i0; i <= i1; i++) {
				bucket_items[fill[j * buckets_x + i]++] = (uint32_t)n;
			}
		}
	}
}

// Height in whole meters (at least 1) of the tallest building at each grid point.
// Point (i, j) is at world x0 + i * step_x, z0 + j * step_z.
void MapLayers::rasterize(uint8_t *grid, int64_t w, int64_t h, double x0, double z0, double step_x, double step_z) const {
	for (const Building &b : buildings) {
		const Rect2 box = building_box(b);
		const int64_t i0 = maxi(0, (int64_t)std::ceil((box.position.x - x0) / step_x));
		const int64_t i1 = mini(w - 1, (int64_t)std::floor((box.position.x + box.size.x - x0) / step_x));
		const int64_t j0 = maxi(0, (int64_t)std::ceil((box.position.y - z0) / step_z));
		const int64_t j1 = mini(h - 1, (int64_t)std::floor((box.position.y + box.size.y - z0) / step_z));
		if (i0 > i1 || j0 > j1) {
			continue;
		}
		const uint8_t value = (uint8_t)clampl((int64_t)std::ceil(b.height_m()), 1, 255);
		for (int64_t j = j0; j <= j1; j++) {
			for (int64_t i = i0; i <= i1; i++) {
				uint8_t &cell = grid[j * w + i];
				if (value > cell && inside_building(b, x0 + i * step_x, z0 + j * step_z)) {
					cell = value;
				}
			}
		}
	}
}

// --- What the scripts ask --------------------------------------------------------

Dictionary MapLayers::layer_info(int64_t index) const {
	ERR_FAIL_INDEX_V(index, (int64_t)layers.size(), Dictionary());
	const Layer &l = layers[index];
	Dictionary d;
	d["id"] = l.id;
	d["title"] = l.title;
	d["kind"] = l.kind;
	d["color"] = l.color;
	d["shown"] = l.shown;
	d["on_map"] = l.kind == BUILDINGS ? (int64_t)buildings.size() : (int64_t)l.features.size();
	d["count"] = l.count;
	return d;
}

Dictionary MapLayers::feature(int64_t layer, int64_t index) const {
	ERR_FAIL_INDEX_V(layer, (int64_t)layers.size(), Dictionary());
	const Layer &l = layers[layer];
	ERR_FAIL_INDEX_V(index, (int64_t)l.features.size(), Dictionary());
	const Feature &f = l.features[index];
	Dictionary d;
	d["layer"] = layer;
	d["index"] = index;
	d["name"] = f.name;
	d["info"] = f.info;
	d["layer_title"] = l.title;
	d["kind"] = l.kind;
	d["at"] = Vector2(f.label.x, f.label.z);
	d["box"] = f.box;
	return d;
}

// Pairs of pixels for CanvasItem.draw_multiline(). Corners closer than min_px to
// the last one drawn are skipped, so whole counties stay quick to draw.
PackedVector2Array MapLayers::screen_lines(int64_t layer, const Transform3D &camera, const Projection &projection, const Vector2 &size, double min_px) const {
	PackedVector2Array out;
	ERR_FAIL_INDEX_V(layer, (int64_t)layers.size(), out);
	const Layer &l = layers[layer];
	if (l.kind != AREAS && l.kind != LINES) {
		return out;
	}
	const Screen screen(camera, projection, size, 50.0);
	const Vector2 map_size = terrain->size_m();
	const Rect2 map(-map_size * (real_t)0.5, map_size);
	const auto emit = [&](const Vector3 &a, const Vector3 &b) {
		Vector2 fa(a.x, a.z), fb(b.x, b.z);
		double ya = a.y, yb = b.y;
		if (!clip_segment(fa, fb, map, &ya, &yb)) {
			return;
		}
		Vector2 sa, sb;
		if (screen.segment(Vector3(fa.x, (real_t)ya + 5, fa.y), Vector3(fb.x, (real_t)yb + 5, fb.y), sa, sb)) {
			out.push_back(sa);
			out.push_back(sb);
		}
	};
	for (const Feature &f : l.features) {
		for (uint32_t r = f.first; r < f.first + f.rings; r++) {
			const uint32_t first = l.ring_start[r], count = l.ring_start[r + 1] - first;
			if (count < 2) {
				continue;
			}
			const Vector3 *p = l.points.data() + first;
			const bool closed = l.kind == AREAS;
			const uint32_t last = closed ? count : count - 1;
			Vector3 anchor = p[0];
			Vector2 anchor_px;
			bool anchor_seen = screen.point(anchor, anchor_px);
			for (uint32_t k = 1; k <= last; k++) {
				const Vector3 &next = p[k % count];
				Vector2 next_px;
				const bool seen = screen.point(next, next_px);
				if (k < last && seen && anchor_seen && anchor_px.distance_to(next_px) < min_px) {
					continue;
				}
				emit(anchor, next);
				anchor = next;
				anchor_px = next_px;
				anchor_seen = seen;
			}
		}
	}
	return out;
}

// {"at": pixels, "index": features} of the points on screen.
Dictionary MapLayers::screen_points(int64_t layer, const Transform3D &camera, const Projection &projection, const Vector2 &size) const {
	PackedVector2Array at;
	PackedInt32Array which;
	if (layer >= 0 && layer < (int64_t)layers.size()) {
		const Screen screen(camera, projection, size, 30.0);
		const std::vector<Feature> &list = layers[layer].features;
		for (size_t k = 0; k < list.size(); k++) {
			Vector2 px;
			if (list[k].rings == 0 && screen.point(list[k].label + Vector3(0, 2, 0), px) && screen.view.has_point(px)) {
				at.push_back(px);
				which.push_back((int32_t)k);
			}
		}
	}
	Dictionary d;
	d["at"] = at;
	d["index"] = which;
	return d;
}

// {"at", "text", "index"} of the area names worth writing: those that are on
// screen and at least min_px across there.
Dictionary MapLayers::screen_labels(int64_t layer, const Transform3D &camera, const Projection &projection, const Vector2 &size, double min_px) const {
	PackedVector2Array at;
	PackedStringArray text;
	PackedInt32Array which;
	if (layer >= 0 && layer < (int64_t)layers.size() && layers[layer].kind == AREAS) {
		const Screen screen(camera, projection, size, 0.0);
		const std::vector<Feature> &list = layers[layer].features;
		const Vector2 map_size = terrain->size_m();
		const Rect2 map(-map_size * (real_t)0.5, map_size);
		for (size_t k = 0; k < list.size(); k++) {
			const Feature &f = list[k];
			const Rect2 shown = f.box.intersection(map);
			Vector2 px, lo, hi;
			if (!screen.point(f.label, px) || !screen.view.has_point(px)) {
				continue;
			}
			if (!screen.point(Vector3(shown.position.x, f.label.y, shown.position.y), lo) ||
					!screen.point(Vector3(shown.position.x + shown.size.x, f.label.y, shown.position.y + shown.size.y), hi)) {
				continue;
			}
			if (lo.distance_to(hi) >= min_px) {
				at.push_back(px);
				text.push_back(f.name);
				which.push_back((int32_t)k);
			}
		}
	}
	Dictionary d;
	d["at"] = at;
	d["text"] = text;
	d["index"] = which;
	return d;
}

// The smallest area of this layer that holds the spot, as feature(), or {}.
Dictionary MapLayers::area_at(int64_t layer, double x, double z) const {
	ERR_FAIL_INDEX_V(layer, (int64_t)layers.size(), Dictionary());
	const Layer &l = layers[layer];
	if (l.kind != AREAS) {
		return Dictionary();
	}
	int64_t best = -1;
	double smallest = kInf;
	for (size_t k = 0; k < l.features.size(); k++) {
		const Feature &f = l.features[k];
		if (!f.box.has_point(Vector2((real_t)x, (real_t)z)) || area_of(f.box) >= smallest) {
			continue;
		}
		if (inside_rings<Vector3>(l.points.data(), l.ring_start.data() + f.first, f.rings, x, z, x_of3, z_of3)) {
			best = (int64_t)k;
			smallest = area_of(f.box);
		}
	}
	return best < 0 ? Dictionary() : feature(layer, best);
}

// {"use", "height_m", "measured"} of the building at the spot, or {}.
Dictionary MapLayers::building_at(double x, double z) const {
	Dictionary d;
	if (buildings.empty()) {
		return d;
	}
	const Vector2 size = terrain->size_m();
	const int64_t i = (int64_t)std::floor((x + size.x * 0.5) / bucket_m);
	const int64_t j = (int64_t)std::floor((z + size.y * 0.5) / bucket_m);
	if (i < 0 || j < 0 || i >= buckets_x || j >= buckets_z) {
		return d;
	}
	const int64_t cell = j * buckets_x + i;
	for (uint32_t k = bucket_start[cell]; k < bucket_start[cell + 1]; k++) {
		const Building &b = buildings[bucket_items[k]];
		if (inside_building(b, x, z)) {
			d["use"] = b.use < occupancy.size() ? occupancy[b.use] : String("Building");
			d["height_m"] = b.height_m();
			d["measured"] = b.measured();
			return d;
		}
	}
	return d;
}

// Named places and areas whose name holds the text, as feature(). Names that
// start with it come first.
TypedArray<Dictionary> MapLayers::find(const String &text, int64_t limit) const {
	TypedArray<Dictionary> found;
	const String wanted = text.strip_edges();
	if (wanted.is_empty() || limit <= 0) {
		return found;
	}
	struct Hit {
		int64_t layer, index;
		bool starts;
		int64_t length;
	};
	std::vector<Hit> hits;
	for (size_t l = 0; l < layers.size(); l++) {
		const std::vector<Feature> &list = layers[l].features;
		for (size_t k = 0; k < list.size(); k++) {
			const int64_t at = list[k].name.findn(wanted);
			if (at >= 0) {
				hits.push_back({ (int64_t)l, (int64_t)k, at == 0, list[k].name.length() });
			}
		}
	}
	std::stable_sort(hits.begin(), hits.end(), [](const Hit &a, const Hit &b) {
		return a.starts != b.starts ? a.starts : a.length < b.length;
	});
	for (size_t k = 0; k < hits.size() && (int64_t)k < limit; k++) {
		found.push_back(feature(hits[k].layer, hits[k].index));
	}
	return found;
}

// The buildings as an 8-bit picture of the whole map, height in meters, for the
// terrain shader. Pixels are at least 2 m across.
Ref<Image> MapLayers::building_image(int64_t max_px) const {
	const Vector2 size = terrain->size_m();
	const double px = maxf(maxf(size.x, size.y) / maxi(max_px, 1), 2.0);
	const int64_t w = maxi(1, (int64_t)std::ceil(size.x / px)), h = maxi(1, (int64_t)std::ceil(size.y / px));
	PackedByteArray data;
	data.resize(w * h);
	data.fill(0);
	const double step_x = size.x / w, step_z = size.y / h;
	rasterize(data.ptrw(), w, h, -size.x * 0.5 + step_x * 0.5, -size.y * 0.5 + step_z * 0.5, step_x, step_z);
	return Image::create_from_data(w, h, false, Image::FORMAT_R8, data);
}

// Solid buildings within radius_m of the center, nearest first: walls from just
// below the lowest ground under each to its height above the ground in the middle,
// and a flat roof. Vertex colors show what each is used for.
Ref<ArrayMesh> MapLayers::building_mesh(const Vector2 &center, double radius_m, int64_t max_buildings) const {
	Ref<ArrayMesh> mesh;
	mesh.instantiate();
	if (buildings.empty()) {
		return mesh;
	}
	const Vector2 size = terrain->size_m();
	const int64_t i0 = clampl((int64_t)std::floor((center.x - radius_m + size.x * 0.5) / bucket_m), 0, buckets_x - 1);
	const int64_t i1 = clampl((int64_t)std::floor((center.x + radius_m + size.x * 0.5) / bucket_m), 0, buckets_x - 1);
	const int64_t j0 = clampl((int64_t)std::floor((center.y - radius_m + size.y * 0.5) / bucket_m), 0, buckets_z - 1);
	const int64_t j1 = clampl((int64_t)std::floor((center.y + radius_m + size.y * 0.5) / bucket_m), 0, buckets_z - 1);
	std::vector<std::pair<float, uint32_t>> near;
	for (int64_t j = j0; j <= j1; j++) {
		for (int64_t i = i0; i <= i1; i++) {
			const int64_t cell = j * buckets_x + i;
			for (uint32_t k = bucket_start[cell]; k < bucket_start[cell + 1]; k++) {
				const uint32_t n = bucket_items[k];
				const Vector2 first = building_points[buildings[n].first];
				// A building that spans several squares is taken in the square of its first corner only.
				const int64_t home_i = (int64_t)std::floor((first.x + size.x * 0.5) / bucket_m);
				const int64_t home_j = (int64_t)std::floor((first.y + size.y * 0.5) / bucket_m);
				if ((clampl(home_i, 0, buckets_x - 1) != i || clampl(home_j, 0, buckets_z - 1) != j)) {
					continue;
				}
				const float d = first.distance_to(center);
				if (d <= radius_m) {
					near.push_back({ d, n });
				}
			}
		}
	}
	std::sort(near.begin(), near.end());
	if ((int64_t)near.size() > max_buildings) {
		near.resize(max_buildings);
	}
	PackedVector3Array verts, normals;
	PackedColorArray colors;
	PackedInt32Array indices;
	Geometry2D *geometry = Geometry2D::get_singleton();
	for (const auto &item : near) {
		const Building &b = buildings[item.second];
		const Vector2 *p = building_points.data() + b.first;
		double sum_area = 0.0, base = kInf;
		Vector2 middle;
		for (int i = 0, j = b.count - 1; i < b.count; j = i++) {
			sum_area += (double)p[j].x * p[i].y - (double)p[i].x * p[j].y;
			middle += p[i];
			base = minf(base, terrain->get_height(p[i].x, p[i].y));
		}
		middle /= (real_t)b.count;
		const double top = terrain->get_height(middle.x, middle.y) + b.height_m();
		base -= 0.5;
		const Color color = use_color(b.use);
		const Color wall = color.darkened(0.12f);
		for (int i = 0; i < b.count; i++) {
			const Vector2 a = p[i], c = p[(i + 1) % b.count];
			Vector2 out(c.y - a.y, -(c.x - a.x)); // outward for one winding
			if (sum_area < 0.0) {
				out = -out;
			}
			const Vector3 n = Vector3(out.x, 0, out.y).normalized();
			const int32_t at = (int32_t)verts.size();
			verts.push_back(Vector3(a.x, (real_t)base, a.y));
			verts.push_back(Vector3(c.x, (real_t)base, c.y));
			verts.push_back(Vector3(c.x, (real_t)top, c.y));
			verts.push_back(Vector3(a.x, (real_t)top, a.y));
			for (int k = 0; k < 4; k++) {
				normals.push_back(n);
				colors.push_back(wall);
			}
			for (int32_t k : { 0, 1, 2, 0, 2, 3 }) {
				indices.push_back(at + k);
			}
		}
		PackedVector2Array outline;
		for (int i = 0; i < b.count; i++) {
			outline.push_back(p[i]);
		}
		const PackedInt32Array roof = geometry->triangulate_polygon(outline);
		const int32_t at = (int32_t)verts.size();
		for (int i = 0; i < b.count; i++) {
			verts.push_back(Vector3(p[i].x, (real_t)top, p[i].y));
			normals.push_back(Vector3(0, 1, 0));
			colors.push_back(color);
		}
		for (int64_t k = 0; k < roof.size(); k++) {
			indices.push_back(at + roof[k]);
		}
	}
	if (verts.is_empty()) {
		return mesh;
	}
	Array arrays;
	arrays.resize(Mesh::ARRAY_MAX);
	arrays[Mesh::ARRAY_VERTEX] = verts;
	arrays[Mesh::ARRAY_NORMAL] = normals;
	arrays[Mesh::ARRAY_COLOR] = colors;
	arrays[Mesh::ARRAY_INDEX] = indices;
	mesh->add_surface_from_arrays(Mesh::PRIMITIVE_TRIANGLES, arrays);
	return mesh;
}

void MapLayers::_bind_methods() {
	BIND_ENUM_CONSTANT(AREAS);
	BIND_ENUM_CONSTANT(LINES);
	BIND_ENUM_CONSTANT(POINTS);
	BIND_ENUM_CONSTANT(BUILDINGS);
	BIND_AS(MapLayers, Variant::STRING, title, PROPERTY_USAGE_NONE);
	BIND_AS(MapLayers, Variant::STRING, path, PROPERTY_USAGE_NONE);
	BIND_AS(MapLayers, Variant::PACKED_STRING_ARRAY, occupancy, PROPERTY_USAGE_NONE);
	BIND_AS(MapLayers, Variant::PACKED_BYTE_ARRAY, building_grid, PROPERTY_USAGE_NONE);
	STATIC(MapLayers, load, "manifest_path", "terrain");
	STATIC(MapLayers, progress);
	STATIC(MapLayers, to_world, "lat0", "lon0", "lat", "lon");
	ClassDB::bind_method(D_METHOD("layer_count"), &MapLayers::layer_count);
	ClassDB::bind_method(D_METHOD("layer_info", "layer"), &MapLayers::layer_info);
	ClassDB::bind_method(D_METHOD("feature", "layer", "index"), &MapLayers::feature);
	ClassDB::bind_method(D_METHOD("building_count"), &MapLayers::building_count);
	ClassDB::bind_method(D_METHOD("screen_lines", "layer", "camera", "projection", "size", "min_px"), &MapLayers::screen_lines);
	ClassDB::bind_method(D_METHOD("screen_points", "layer", "camera", "projection", "size"), &MapLayers::screen_points);
	ClassDB::bind_method(D_METHOD("screen_labels", "layer", "camera", "projection", "size", "min_px"), &MapLayers::screen_labels);
	ClassDB::bind_method(D_METHOD("area_at", "layer", "x", "z"), &MapLayers::area_at);
	ClassDB::bind_method(D_METHOD("building_at", "x", "z"), &MapLayers::building_at);
	ClassDB::bind_method(D_METHOD("find", "text", "limit"), &MapLayers::find);
	ClassDB::bind_method(D_METHOD("building_image", "max_px"), &MapLayers::building_image);
	ClassDB::bind_method(D_METHOD("building_mesh", "center", "radius_m", "max_buildings"), &MapLayers::building_mesh);
}
