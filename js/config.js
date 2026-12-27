/* ==========================================================================
   config.js - the only file you edit to point the portal at your accounts.
   The anon key is meant to be public: row level security in
   supabase/schema.sql decides what each signed-in person can see.
   ========================================================================== */

const PortalConfig = (function () {
    'use strict';
    return {
        SITE_NAME: 'nbdronemap',

        // Supabase > Project Settings > API
        SUPABASE_URL: 'https://YOUR-PROJECT-REF.supabase.co',
        SUPABASE_ANON_KEY: 'YOUR-SUPABASE-ANON-KEY',

        // Edge functions: signed R2 upload/download links, and Stripe payment pages
        SIGN_FUNCTION: 'r2-sign',
        PAY_FUNCTION: 'payments',

        // Map start view (New Brunswick)
        MAP_CENTER: [46.5, -66.2],
        MAP_ZOOM: 7,

        // Uploads
        UPLOAD_CONCURRENCY: 4,
        UPLOAD_SIGN_BATCH: 200,      // files signed per request to the edge function
        ACCEPT: '.jpg,.jpeg,.tif,.tiff,.png,.dng,.zip,.txt,.csv,.mrk,.obs,.srt,.json',

        // What customers can ask for
        PRODUCTS: [
            ['orthophoto', 'Orthophoto (map image)'],
            ['dsm', 'Surface model (DSM)'],
            ['dtm', 'Terrain model (DTM)'],
            ['pointcloud', 'Point cloud'],
            ['model', '3D model'],
            ['contours', 'Contours']
        ],

        // Largest flight request area a customer may draw, in hectares
        MAX_REQUEST_HA: 2000
    };
})();
