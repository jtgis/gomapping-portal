/* ==========================================================================
   map.js - Leaflet map, basemaps, drawing a request area, showing job areas
   and result previews
   ========================================================================== */

const PortalMap = (function () {
    'use strict';

    let map = null;
    const base = {};
    let currentBase = 'imagery';
    let jobLayer = null;      // areas of the jobs in the list
    let focusLayer = null;    // the job being looked at
    let drawnLayer = null;    // area being drawn for a new request
    let previewLayer = null;  // orthophoto preview overlay
    let drawHandler = null;
    let hintEl = null;

    function init() {
        map = L.map('map', {
            center: PortalConfig.MAP_CENTER,
            zoom: PortalConfig.MAP_ZOOM,
            minZoom: 4, maxZoom: 21,
            zoomControl: false
        });

        base.imagery = L.tileLayer('https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}', {
            maxZoom: 21, maxNativeZoom: 19, attribution: 'Imagery &copy; Esri'
        });
        base.street = L.tileLayer('https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png', {
            maxZoom: 21, maxNativeZoom: 19, attribution: '&copy; OpenStreetMap contributors'
        });
        base[currentBase].addTo(map);

        map.createPane('previewPane').style.zIndex = 390;
        jobLayer = L.featureGroup().addTo(map);
        focusLayer = L.featureGroup().addTo(map);

        document.getElementById('btn-zoom-in').onclick = () => map.zoomIn();
        document.getElementById('btn-zoom-out').onclick = () => map.zoomOut();
        document.getElementById('btn-reset').onclick = () => map.setView(PortalConfig.MAP_CENTER, PortalConfig.MAP_ZOOM);
        document.getElementById('btn-basemap').onclick = toggleBase;
        document.getElementById('btn-locate').onclick = () => {
            map.locate({ setView: true, maxZoom: 16 });
        };
        map.on('locationerror', () => U.toast('Your location isn\'t available'));
        return map;
    }

    function toggleBase() {
        map.removeLayer(base[currentBase]);
        currentBase = currentBase === 'imagery' ? 'street' : 'imagery';
        base[currentBase].addTo(map);
        base[currentBase].bringToBack();
    }

    const STYLE = { color: '#fbbf24', weight: 2, fillOpacity: 0.12 };
    const FOCUS = { color: '#2563eb', weight: 3, fillOpacity: 0.08 };

    function showJobs(jobs, onClick) {
        jobLayer.clearLayers();
        (jobs || []).forEach(j => {
            if (!j.area) return;
            const l = L.geoJSON(j.area, { style: STYLE });
            l.bindTooltip(U.esc(j.title), { sticky: true });
            if (onClick) l.on('click', () => onClick(j.id));
            jobLayer.addLayer(l);
        });
    }

    function focusJob(j) {
        focusLayer.clearLayers();
        clearPreview();
        if (!j || !j.area) return;
        const l = L.geoJSON(j.area, { style: FOCUS });
        focusLayer.addLayer(l);
        map.fitBounds(l.getBounds(), { padding: [60, 60], maxZoom: 18 });
    }

    function clearFocus() { focusLayer.clearLayers(); clearPreview(); }

    function showPreview(url, bounds) {
        clearPreview();
        if (!url || !bounds) return;
        previewLayer = L.imageOverlay(url, bounds, { pane: 'previewPane', opacity: 1 }).addTo(map);
        map.fitBounds(bounds, { padding: [40, 40] });
    }
    function clearPreview() {
        if (previewLayer) { map.removeLayer(previewLayer); previewLayer = null; }
    }

    // ---- Drawing a request area ----
    function startDraw(onDone, shape) {
        stopDraw();
        clearDrawn();
        const opts = { shapeOptions: FOCUS, showArea: false, allowIntersection: false };
        drawHandler = shape === 'rectangle'
            ? new L.Draw.Rectangle(map, opts)
            : new L.Draw.Polygon(map, opts);
        drawHandler.enable();
        showHint(shape === 'rectangle'
            ? 'Drag a box over the area you want mapped'
            : 'Click around the area you want mapped, then click the first point to finish');
        map.once(L.Draw.Event.CREATED, (e) => {
            hideHint();
            drawnLayer = e.layer.addTo(map);
            drawHandler = null;
            onDone(drawnLayer.toGeoJSON().geometry);
        });
    }
    function stopDraw() {
        if (drawHandler) { drawHandler.disable(); drawHandler = null; }
        map.off(L.Draw.Event.CREATED);
        hideHint();
    }
    function clearDrawn() {
        if (drawnLayer) { map.removeLayer(drawnLayer); drawnLayer = null; }
    }

    function showHint(text) {
        hideHint();
        hintEl = document.createElement('div');
        hintEl.className = 'draw-hint';
        hintEl.textContent = text;
        document.body.appendChild(hintEl);
    }
    function hideHint() { if (hintEl) { hintEl.remove(); hintEl = null; } }

    return { init, showJobs, focusJob, clearFocus, showPreview, clearPreview, startDraw, stopDraw, clearDrawn,
        get map() { return map; } };
})();
