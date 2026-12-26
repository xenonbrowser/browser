() => performance.getEntriesByName("first-contentful-paint").length > 0
    || !!document.body?.checkVisibility({ opacityProperty: true, visibilityProperty: true })
    && !!document.body.innerText.trim()
