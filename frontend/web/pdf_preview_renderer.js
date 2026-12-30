(function() {
    const assetRoot = new URL('./', document.currentScript.src);
    // Parsed documents stay open while their pages are being looked at.
    const open = new Map();
    const maxOpen = 3;
    let library;
    let attempts = 0;

    function loadLibrary() {
        if (!library) {
            const url = new URL('vendor/pdfjs/bootstrap.mjs', assetRoot);
            if (attempts++) url.searchParams.set('retry', String(attempts));
            library = import(url.href).then(() => {
                window.pdfjsLib.GlobalWorkerOptions.workerSrc =
                    new URL('vendor/pdfjs/pdf.worker.min.mjs', assetRoot).href;
                return window.pdfjsLib;
            }).catch(error => {
                library = null;
                throw error;
            });
        }
        return library;
    }

    function release(key) {
        const entry = open.get(key);
        open.delete(key);
        entry?.task.then(task => task.destroy()).catch(() => {});
    }

    function openDocument(key, bytes) {
        let entry = open.get(key);
        open.delete(key);
        if (!entry) {
            const task = loadLibrary().then(pdfjs => pdfjs.getDocument({
                // pdf.js takes ownership of the buffer, and the app still needs its copy.
                data: bytes.slice(), isEvalSupported: false, enableScripting: false,
                disableRange: true, disableStream: true
            }));
            entry = {task, users: 0, pdf: task.then(t => t.promise)};
            entry.pdf.catch(() => { if (open.get(key) === entry) release(key); });
        }
        open.set(key, entry);
        for (const [other, value] of open) {
            if (open.size <= maxOpen) break;
            if (other !== key && !value.users) release(other);
        }
        return entry;
    }

    window.achupporiReleasePdf = function(key) {
        if (key) release(key);
        else [...open.keys()].forEach(release);
    };

    // Resolves to PNG bytes, or null when the page cannot be drawn.
    window.achupporiRenderPdfPage = async function(key, bytes, number, longestSide) {
        const entry = openDocument(key, bytes);
        entry.users++;
        const canvas = document.createElement('canvas');
        try {
            const pdf = await entry.pdf;
            const page = await pdf.getPage(number);
            const {width, height} = page.getViewport({scale: 1});
            if (!(width > 0 && height > 0) || !Number.isFinite(width * height)) return null;
            const viewport = page.getViewport({scale: longestSide / Math.max(width, height)});
            canvas.width = Math.max(1, Math.round(viewport.width));
            canvas.height = Math.max(1, Math.round(viewport.height));
            await page.render({canvasContext: canvas.getContext('2d'), viewport}).promise;
            const blob = await new Promise(resolve => canvas.toBlob(resolve, 'image/png'));
            return blob ? new Uint8Array(await blob.arrayBuffer()) : null;
        } catch {
            return null;
        } finally {
            entry.users--;
            canvas.width = 0;
        }
    };
})();
