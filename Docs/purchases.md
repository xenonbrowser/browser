# In-app purchases

Before launch, create these in-app purchases for Xenon Browser in App Store Connect. Both plans belong to the same level in the Xenon Supporter subscription group. Prices are US storefront prices. Settings uses the prices StoreKit returns.

| Product ID | Type | US price |
| --- | --- | --- |
| dev.kil.xenon.supporter.monthly | Auto-renewing monthly | $2.99 |
| dev.kil.xenon.supporter.annual | Auto-renewing yearly | $29.99 |
| dev.kil.xenon.tip.199 | Consumable | $1.99 |
| dev.kil.xenon.tip.499 | Consumable | $4.99 |
| dev.kil.xenon.tip.999 | Consumable | $9.99 |
| dev.kil.xenon.tip.2499 | Consumable | $24.99 |
| dev.kil.xenon.tip.4999 | Consumable | $49.99 |

The Xenon scheme uses `Config/Support.storekit` for local runs. The hosted SupportStoreTests suite uses the same catalog. Tips are repeatable. A verified, unrefunded tip unlocks the corresponding app icon, theme and start page background, plus each lower set. Opal starts at $4.99, Alloy at $9.99, Gold at $24.99 and Diamond at $49.99. The product ID identifies the tier across storefronts. Smaller tips do not add up. Subscription access covers the supporter icons, themes, backgrounds and badge. The four tip sets require a qualifying tip, even for subscribers.

Xenon uses `SKIncludeConsumableInAppPurchaseHistory` to read finished tips on restore. It checks for a qualifying transaction without awarding credits or replaying purchases. After a refund the highest remaining verified tip determines which tip sets stay available, independently of a subscription. Each finished check is also saved on the device, only to draw the chosen theme and background until the next launch's check answers. Icons, the badge and the widget always wait for that check. Browsing and existing customization stay free. Xenon has no accounts or Sync yet. Both are planned, and both will be free.
