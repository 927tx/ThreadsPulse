(() => {
    "use strict";

    if (window.__openThreadsInitialized) return;
    window.__openThreadsInitialized = true;

    let attemptedUrl = null;
    let redirecting = false;

    function isThreadsHost(hostname) {
        return /^(?:(?:www|m)\.)?threads\.(?:net|com)$/i.test(hostname);
    }

    function canonicalThreadsUrl(locationUrl) {
        try {
            const url = new URL(locationUrl);

            if (!isThreadsHost(url.hostname) || !/^https?:$/.test(url.protocol) ||
                url.username || url.password || url.port ||
                /\/(?:login|oauth2?|authorize|auth|accounts)(?:\/|$)/i.test(decodeURIComponent(url.pathname))) {
                return null;
            }

            url.protocol = "https:";
            url.hostname = "www.threads.com";

            [
                "utm_source",
                "utm_medium",
                "utm_campaign",
                "utm_content",
                "utm_term",
                "igshid"
            ].forEach(key => {
                url.searchParams.delete(key);
            });

            return url;
        } catch (error) {
            console.error(
                "Open Threads: Invalid URL",
                error
            );

            return null;
        }
    }

    function decodedSegment(segment) {
        try {
            const plain = decodeURIComponent(segment);
            return /^[A-Za-z0-9._@-]+$/.test(plain) ? plain : "";
        } catch {
            return "";
        }
    }

    function getPostShortcode(url) {
        const segments = url.pathname
            .split("/")
            .filter(Boolean).map(decodedSegment);

        const postIndex = segments.indexOf("post");

        if (
            postIndex >= 0 &&
            segments[postIndex + 1]
        ) {
            return segments[postIndex + 1];
        }

        if (
            segments[0] === "t" &&
            segments[1]
        ) {
            return segments[1];
        }

        return null;
    }

    function getUsername(url) {
        const segments = url.pathname
            .split("/")
            .filter(Boolean).map(decodedSegment);

        if (
            segments.length === 1 &&
            segments[0].startsWith("@")
        ) {
            const username = segments[0].slice(1);

            return username || null;
        }

        return null;
    }

    function buildAppUrl(url) {
        const shortcode = getPostShortcode(url);

        if (shortcode) {
            return (
                "barcelona://media?shortcode=" +
                encodeURIComponent(shortcode)
            );
        }

        const username = getUsername(url);

        if (username) {
            return (
                "barcelona://user?username=" +
                encodeURIComponent(username)
            );
        }

        const webUrl = url.toString();
        const encoded = encodeURIComponent(webUrl);

        return (
            "barcelona://inter_app_redirect?url=" +
            encoded +
            "&target_url=" +
            encoded +
            "&web_url=" +
            encoded
        );
    }

    function openInThreads() {
        if (redirecting) return;

        const url = canonicalThreadsUrl(
            window.location.href
        );

        if (!url) return;

        const webUrl = url.toString();

        if (attemptedUrl === webUrl) return;

        const appUrl = buildAppUrl(url);

        attemptedUrl = webUrl;
        redirecting = true;

        console.log(
            "Open Threads:",
            webUrl,
            appUrl
        );

        window.location.href = appUrl;
    }

    function handleNavigation() {
        const url = canonicalThreadsUrl(
            window.location.href
        );

        if (!url) return;

        const webUrl = url.toString();

        if (attemptedUrl === webUrl) return;

        redirecting = false;
        openInThreads();
    }

    openInThreads();

    const originalPushState = history.pushState;

    history.pushState = function (...args) {
        const result = originalPushState.apply(
            this,
            args
        );

        setTimeout(handleNavigation, 0);

        return result;
    };

    const originalReplaceState = history.replaceState;

    history.replaceState = function (...args) {
        const result = originalReplaceState.apply(
            this,
            args
        );

        setTimeout(handleNavigation, 0);

        return result;
    };

    window.addEventListener("popstate", () => {
        setTimeout(handleNavigation, 0);
    });

    window.addEventListener("pageshow", () => {
        setTimeout(handleNavigation, 0);
    });
})();
