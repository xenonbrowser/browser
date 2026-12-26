() => [document.querySelector('link[rel~=apple-touch-icon][href]'),
 Array.from(document.querySelectorAll('link[rel~=icon][href]')).pop()].map(link => link ? link.href : '')
