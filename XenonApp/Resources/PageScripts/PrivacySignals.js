(sendGlobalPrivacyControl, sendDoNotTrack) => {
  const define = (object, key, getter) => {
    try { Object.defineProperty(object, key, { get: getter, configurable: true }); } catch (_) {}
  };
  if (sendGlobalPrivacyControl) {
    define(Navigator.prototype, 'globalPrivacyControl', () => true);
  }
  if (sendDoNotTrack) {
    define(Navigator.prototype, 'doNotTrack', () => '1');
  }
}
