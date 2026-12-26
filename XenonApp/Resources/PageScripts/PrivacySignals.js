(fingerprintProtection, sendGlobalPrivacyControl, sendDoNotTrack) => {
  const define = (object, key, getter) => {
    try { Object.defineProperty(object, key, { get: getter, configurable: true }); } catch (_) {}
  };
  if (fingerprintProtection) {
    // WebKit already rounds the core count to 4 or 8. Leave it and the automation status
    // alone: a replaced getter makes bot checks, such as Costco's, refuse the page's requests.
    const original = HTMLCanvasElement.prototype.toDataURL;
    HTMLCanvasElement.prototype.toDataURL = function(...args) {
      try {
        const context = this.getContext('2d');
        if (context && this.width && this.height) {
          const pixel = context.getImageData(0, 0, 1, 1);
        const originalPixel = new Uint8ClampedArray(pixel.data);
        pixel.data[0] ^= 1;
        context.putImageData(pixel, 0, 0);
        const result = original.apply(this, args);
        pixel.data.set(originalPixel);
        context.putImageData(pixel, 0, 0);
        return result;
      }
    } catch (_) {}
    return original.apply(this, args);
    };
  }
  if (sendGlobalPrivacyControl) {
    define(Navigator.prototype, 'globalPrivacyControl', () => true);
  }
  if (sendDoNotTrack) {
    define(Navigator.prototype, 'doNotTrack', () => '1');
  }
}
