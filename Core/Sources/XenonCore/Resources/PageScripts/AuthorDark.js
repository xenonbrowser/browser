() => {
  const appearance = matchMedia('(prefers-color-scheme: dark)');
  return (scheme = getComputedStyle(document.documentElement).colorScheme) => {
    if (scheme === 'normal') {
      scheme = document.querySelector('meta[name="color-scheme" i]')?.content ?? '';
    }
    const tokens = scheme.toLowerCase().split(/\s+/);
    return tokens.includes('dark') && (!tokens.includes('light') || appearance.matches);
  };
}
