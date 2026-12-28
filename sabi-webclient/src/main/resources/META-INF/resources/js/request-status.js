// Keep the live region mounted so assistive technology can announce the change.
(() => {
    const status = document.getElementById('request-status');
    let pending = 0;
    let timer;

    function start() {
        if (++pending === 1) {
            timer = setTimeout(() => {
                status.textContent = status.dataset.message;
            }, 300);
        }
    }

    function finish() {
        if (pending > 0 && --pending === 0) {
            clearTimeout(timer);
            status.textContent = '';
        }
    }

    // PrimeFaces fires complete after both successful and failed requests.
    if (window.jQuery) {
        jQuery(document).on('pfAjaxSend', start).on('pfAjaxComplete', finish);
    }

    window.sabiFetch = async (...args) => {
        start();
        try {
            return await fetch(...args);
        } finally {
            finish();
        }
    };

    // A download or HTTP 204 can leave the document open without an abort event.
    window.navigation?.addEventListener('navigate', event => {
        if (event.destination.sameDocument || event.downloadRequest !== null) return;
        start();
        const timeout = setTimeout(done, 30000);
        function done() {
            clearTimeout(timeout);
            event.signal.removeEventListener('abort', done);
            window.removeEventListener('pagehide', done);
            finish();
        }
        event.signal.addEventListener('abort', done);
        window.addEventListener('pagehide', done);
    });
})();
