/* ==========================================================================
   quote.js - suggested price for a flight request (admin only, a starting
   point you adjust before sending).

   price = base fee
         + area rate  x max(area, minimum area)
         + km rate    x round-trip driving km beyond the free distance
         + walk-in    x (metres from the nearest road / 100)

   Driving distance is estimated as straight-line distance x ROAD_FACTOR.
   Distance to the road comes from OpenStreetMap through the Overpass API.
   See docs/PLAN.md for how to grow this into a proper calculator.
   ========================================================================== */

const Quote = (function () {
    'use strict';

    const ROAD_FACTOR = 1.3;
    const OVERPASS = 'https://overpass-api.de/api/interpreter';
    const ROAD_TYPES = 'motorway|trunk|primary|secondary|tertiary|unclassified|residential|service|track';

    function areaHa(geom) {
        return turf.area({ type: 'Feature', geometry: geom, properties: {} }) / 10000;
    }

    function kmFromHome(geom, s) {
        if (s.home_lat == null || s.home_lon == null) return null;
        const c = turf.centroid(geom);
        return turf.distance(turf.point([s.home_lon, s.home_lat]), c, { units: 'kilometers' });
    }

    // Metres from the area's nearest edge to the nearest mapped road, searching
    // up to 3 km out. Returns 0 if a road crosses or touches the area.
    async function metresFromRoad(geom) {
        const bbox = turf.bbox(turf.buffer(geom, 3, { units: 'kilometers' }));
        const q = '[out:json][timeout:20];way["highway"~"^(' + ROAD_TYPES + ')$"](' +
            [bbox[1], bbox[0], bbox[3], bbox[2]].join(',') + ');out geom;';
        const res = await fetch(OVERPASS, { method: 'POST', body: 'data=' + encodeURIComponent(q) });
        if (!res.ok) throw new Error('Road lookup failed');
        const data = await res.json();
        const outline = turf.polygonToLine(geom);
        const lines = outline.type === 'FeatureCollection' ? outline.features : [outline];
        let best = Infinity;
        for (const w of data.elements || []) {
            if (!w.geometry || w.geometry.length < 2) continue;
            const road = turf.lineString(w.geometry.map(p => [p.lon, p.lat]));
            if (turf.booleanIntersects(road, geom)) return 0;
            for (const pt of turf.explode(road).features) {
                for (const ln of lines) {
                    best = Math.min(best, turf.pointToLineDistance(pt, ln, { units: 'meters' }));
                }
            }
        }
        return best === Infinity ? null : best;
    }

    async function estimate(geom, s) {
        const ha = areaHa(geom);
        const oneWay = kmFromHome(geom, s);
        const driveKm = oneWay == null ? null : oneWay * ROAD_FACTOR;
        let roadM = null, roadNote = '';
        try { roadM = await metresFromRoad(geom); } catch (e) { roadNote = 'road lookup failed'; }

        const parts = [];
        const add = (label, amount) => parts.push({ label, amount: Math.round(amount * 100) / 100 });
        add('Base fee', Number(s.quote_base_fee));
        add('Area ' + ha.toFixed(1) + ' ha', Number(s.quote_per_ha) * Math.max(ha, Number(s.quote_min_ha)));
        if (driveKm != null) {
            const billable = Math.max(0, driveKm - Number(s.quote_free_km)) * 2;
            add('Travel ~' + Math.round(driveKm) + ' km each way', billable * Number(s.quote_per_km));
        }
        if (roadM != null) add('Walk-in ' + Math.round(roadM) + ' m from road', (roadM / 100) * Number(s.quote_road_per_100m));

        const total = parts.reduce((a, p) => a + p.amount, 0);
        return {
            total: Math.ceil(total / 5) * 5,   // round up to the next $5
            parts,
            notes: [
                driveKm == null ? 'Set your home location in Admin > Settings to include travel.' : '',
                roadNote
            ].filter(Boolean)
        };
    }

    return { areaHa, estimate };
})();
