/*
 * Google Analytics 4, gated behind a cookie-consent banner.
 *
 * No analytics script is loaded and no cookie is set until the visitor clicks
 * "Accept". The choice is remembered in localStorage, so the banner is shown
 * once. This single file is the only place that holds the Measurement ID; it is
 * shared by the landing page (web/index.html, via a symlink) and the Sphinx
 * docs (referenced from conf.py through html_js_files).
 */
(function () {
  "use strict";

  // The GA4 Measurement ID for the knit.sh property (format G-XXXXXXXXXX).
  var MEASUREMENT_ID = "G-THL4T0M3DY";
  // Remembers the visitor's choice: "granted" or "denied".
  var STORAGE_KEY = "knit-analytics-consent";

  function readChoice() {
    try {
      return window.localStorage.getItem(STORAGE_KEY);
    } catch (e) {
      return null;
    }
  }

  function writeChoice(value) {
    try {
      window.localStorage.setItem(STORAGE_KEY, value);
    } catch (e) {
      /* Private mode or disabled storage: fall through without remembering. */
    }
  }

  function loadGoogleAnalytics() {
    var tag = document.createElement("script");
    tag.async = true;
    tag.src = "https://www.googletagmanager.com/gtag/js?id=" + MEASUREMENT_ID;
    document.head.appendChild(tag);

    window.dataLayer = window.dataLayer || [];
    function gtag() {
      window.dataLayer.push(arguments);
    }
    window.gtag = gtag;
    gtag("js", new Date());
    gtag("config", MEASUREMENT_ID);
  }

  function showBanner() {
    var banner = document.createElement("div");
    banner.className = "consent-banner";
    banner.setAttribute("role", "dialog");
    banner.setAttribute("aria-live", "polite");
    banner.setAttribute("aria-label", "Cookie consent");
    banner.innerHTML =
      '<p class="consent-banner__text">' +
      "Knit uses Google Analytics to understand site traffic. " +
      "Nothing is collected until you accept. " +
      'See our <a class="consent-banner__link" href="/privacy.html">privacy policy</a>.' +
      "</p>" +
      '<div class="consent-banner__actions">' +
      '<button class="consent-banner__btn consent-banner__btn--decline" type="button">Decline</button>' +
      '<button class="consent-banner__btn consent-banner__btn--accept" type="button">Accept</button>' +
      "</div>";
    document.body.appendChild(banner);

    banner.querySelector(".consent-banner__btn--accept").addEventListener(
      "click",
      function () {
        writeChoice("granted");
        banner.remove();
        loadGoogleAnalytics();
      }
    );
    banner.querySelector(".consent-banner__btn--decline").addEventListener(
      "click",
      function () {
        writeChoice("denied");
        banner.remove();
      }
    );
  }

  function init() {
    if (MEASUREMENT_ID === "G-XXXXXXXXXX") {
      /* ID not configured yet: do nothing so the placeholder never pings GA. */
      return;
    }
    var choice = readChoice();
    if (choice === "granted") {
      loadGoogleAnalytics();
    } else if (choice === "denied") {
      /* Respect the prior decline; show nothing. */
    } else {
      showBanner();
    }
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
})();
