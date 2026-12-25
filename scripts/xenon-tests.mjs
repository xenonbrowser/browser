// Local and hosted Xenon simulator tests. Keep selection and result interpretation independent of Xcode.
import { execFileSync, spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { once } from "node:events";
import { createServer } from "node:http";
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { changedPaths, gitIn, select } from "@maudecode/ci/lib/suites.js";
import durations from "../.github/test-durations.json" with { type: "json" };
import routes from "../.github/ci-suites.json" with { type: "json" };
import { bundleId } from "./distribution.mjs";
import { install } from "./pinned-releases.cjs";
import { recordedMaps, testCoverage, unaffectedBy } from "./ui-test-coverage.mjs";

const hosted = "XenonTests";
const ui = "XenonUITests";
const all = [hosted, ui];
const shortRail = ui + "/EdgeToolbarUITests/testShortEditingRailScrollsToTheLastButton";
const webFields = ["LowWebFieldBottomHidden", "LowWebFieldBottomShown", "FieldInAScrollerThatShrinksForTheKeyboard",
  "FieldInAScrollerThatMeasuresTheKeyboard"].map(name => ui + "/ViewportUITests/test" + name);
const phoneOnly = [shortRail, ...webFields];
// A UI test skips with this reason off the Duo cover. Affected runs have no Duo, and a method selected alone must execute.
const duoCover = '"Requires the Duo cover display"';
const topAddress = ui + "/StartPageUITests/testTopAddressLeavesTheStartPageMarkClear";
const resizeHighlight = ui + "/SettingsUITests/testResizingKeepsTheSecondHighlightInView";
const phone = [
  hosted + "/BrowserSessionTests",
  ui + "/XenonUITests/testTabsCanCloseAPageWhileItsRendererIsWaiting",
  ui + "/XenonUITests/testTypingAnAddressSuggestsASiteToOpen",
  ui + "/XenonUITests/testReturnOpensTheCompletedLocalService",
  ...phoneOnly,
];

// Mean first-attempt seconds per iPad UI method across GetMac runs 50055995952
// and 50067331497, rounded by class. Count new tests even before they have timings.
const getMacSeconds = {
  AddressUITests: 51, EdgeToolbarUITests: 28, LibraryUITests: 40, PageToolsUITests: 32,
  SettingsUITests: 39, StartPageUITests: 67, TabOverviewUITests: 24, ViewportUITests: 36, XenonUITests: 19,
};

// Keep each class and its fixture together. Place the most expensive classes first, breaking
// ties in file order so independent machines always agree on the partition.
export function regressionShards(files, total) {
  if (total !== 3 && total !== 5) throw new Error("Expected three or five regression shards");
  const shards = Array.from({ length: total }, () => ({ pad: [], handset: [] }));
  shards[0].pad.push(hosted);
  shards.at(-1).handset = phone;
  const classes = [];
  for (const [file, source] of files) {
    const name = file.replace(/\.swift$/, "");
    const declarations = [...source.matchAll(/\bclass\s+(\w+)\s*:/g)];
    const count = source.match(/\bfunc\s+test\w*\s*\(/g)?.length ?? 0;
    if (name === "BrowserUITests" && declarations.length === 1 && !count) continue;
    if (declarations.length !== 1 || declarations[0][1] !== name || !name.endsWith("UITests") || !count) {
      // New file conventions must not silently drop any UI tests.
      shards[1].pad.push(ui);
      return shards;
    }
    const cost = total === 3 ? count * (getMacSeconds[name] ?? 35) : count;
    classes.push({ id: ui + "/" + name, cost });
  }
  if (!classes.length) throw new Error("No UI test classes found");
  // Reserve seconds on GetMac for hosted iPad tests, package checks and the phone run.
  // GitHub uses method counts and runs the phone independently on its fifth Mac.
  const loads = total === 3 ? [360, 120, 300] : [8, 2, 0, 0];
  // Exercise WebKit on the hosted target before the address suite's loopback pages.
  const addressClass = classes.findIndex(item => item.id === ui + "/AddressUITests");
  if (addressClass >= 0) {
    const [item] = classes.splice(addressClass, 1);
    shards[0].pad.push(item.id);
    loads[0] += item.cost;
  }
  for (const { id, cost } of classes.sort((a, b) => b.cost - a.cost)) {
    const index = loads.indexOf(Math.min(...loads));
    shards[index].pad.push(id);
    loads[index] += cost;
  }
  return shards;
}

// Keep the per-feature owners here. UI selectors cover interactions, while app-hosted
// tests exercise the real store and WebKit without driving the accessibility tree.
const session = hosted + "/BrowserSessionTests";
const privacy = hosted + "/BrowserPrivacyTests";
// Locking the original profile withdraws its widget and Spotlight copies.
const systemCopies = ["testLockRetriesEachFailedWithdrawalOnActivationAndExportsNothingNew",
  "testWithdrawalSurvivesRelaunchAndDiscardsReadingChangesFromTheStaleWidget",
  "testALatePublishCannotRestoreWithdrawnCopies"].map(method => session + "/" + method);
const journey = (suite, method) => ui + "/" + suite + "UITests" + (method ? "/" + method : "");
const reportJourneys = ["testFollowedFixOpensItsInstalledEntry", "testInstalledFixMovesItsOpenedReportToArchived", "testMarkAllAsReadClearsEveryUpdatedReport", "testInstalledFixNoticeOpensTheChangeWithoutAlerts",
  "testStillHappeningSendsANewReportAboutAFixWithoutANote", "testStillHappeningReplacesSettingsWithTheFilledReport",
  "testReportNotificationChoicesStayIndependent", "testReportNotificationOpensDetailsFromMyReports",
  "testReportNotificationOpensDetailsOverSettings", "testReportNotificationOpensDetailsWithNoOpenTabs",
  "testAlwaysFollowHelpFitsBesideOtherInfoButtons", "testReportHighlightReplaysWhenFollowingIsAvailable", "testFeedbackFollowChoiceIsVoluntary", "testFollowedFeedbackOpensVerifiedHistory",
  "testAlwaysFollowSettingOffersSkipAfterRelaunch", "testPrivateGeneralFeedbackDoesNotOfferFollowing",
  "testFeedbackPageKeepsAlwaysFollowAndMovesAlertsToNotifications"].map(name => journey("Settings", name));
const pageAttachment = journey("EdgeToolbar", "testPageReportAttachesAndRemovesTheCurrentScreenshot");
const panelAttachment = journey("EdgeToolbar", "testWholePageReportOfAPanelPageSaysOnlyTheVisibleAreaWasCaptured");
const feedbackImages = [pageAttachment, panelAttachment,
  journey("EdgeToolbar", "testFeedbackMarkupSavesTheSelectedAreaInTheAttachment"),
  journey("EdgeToolbar", "testPastedImagesAttachToTheReportUpToTheLimit")];
const crashReview = journey("Settings", "testUnexpectedCloseOpensCrashReportForReview");
const settings = journey("Settings", "testSettingsSurface");
const holidays = [journey("Settings", "testAutomaticHolidayThemesRemembersTheChristmasOptOut"),
  journey("Settings", "testSnowfallCanStopWithoutDisablingTheChristmasTheme")];
const artwork = hosted + "/SupportStoreTests/testEachThemeBundlesDayAndNightArtwork";
const search = journey("Settings", "testSettingsSearchOpensToolbarsOnTheActiveLayout");
const website = journey("Settings", "testWebsiteSettingsPanel");
const siteLocation = [journey("Xenon", "testAllowedLocationHoldsAfterAReloadAndARelaunch"),
  journey("Xenon", "testDeclinedLocationHoldsUntilWebsiteSettingsAllowsIt"),
  ...["testLocationChoiceBelongsToOneSiteInVisibleRegularTabs", "testUnansweredAndPrivateLocationQuestionsSaveNothing",
    "testPageBeingLeftCannotUseTheNextSitesLocationChoice", "testChangingLocationReloadsOnlyAPageThatHeardAnotherAnswer"]
    .map(name => hosted + "/BrowserPrivacyTests/" + name)];
const serverSignIn = [...["AsksAgainAfterAWrongPassword", "AppearsWhenABookmarkClosesTheLibrary"]
  .map(name => journey("Xenon", "testServerSignIn" + name)),
  journey("Xenon", "testPrivateServerSignInStaysInItsTab"), journey("Xenon", "testCancellingARefusedServerSignInShowsTheServersPage"),
  journey("PageTools", "testPromptShowsTheRequestingOriginAndReturnsTheEditedText"),
  ...["ServerSignInAsksOnlyForTheVisiblePagesOwnServer", "ServerSignInLeavesWithItsPage",
    "ServerSignInStaysWhileItsPageMovesToTheOtherPane",
    "CancelledServerSignInWithoutAPageIsNotADownload"].map(name => privacy + "/test" + name),
  // A download that needs a sign-in opens its page first, where the same question appears.
  hosted + "/DownloadStoreTests/testRetryWithoutASignInReportsTheRefusalAndSavesNothing"];
const siteZoom = journey("Viewport", "testSiteZoomFitsAtTheLargestTextSize");
const toolbarZoom = journey("Viewport", "testToolbarZoomStaysOpenOverThePageAndSavesForTheSite");
const connectionZoom = journey("Viewport", "testConnectionZoomReplacesTheTabsOwnZoom");
const rail = journey("EdgeToolbar", "testCustomizeToolbarFromTheHandle");
const tabs = journey("TabOverview", "testTabOverviewSelectsAndClosesAPrivateTab");
const address = phone.filter(id => id.startsWith(journey("Xenon") + "/"));
// PR smoke is deliberately independent of the full matrix and test:phone.
const launch = session + "/testLaunchDoesNotReadTheLibraryOnMain";
const held = session + "/testAddressAndSplitRemainUsableWhileTheLibraryIsHeld";
const suggestions = [held, session + "/testSuggestionsReuseOneRankingUntilTheEditOrLibraryChanges", ...address];
const privateTabs = hosted + "/BrowserRetentionTests/testPrivateTabsDiscardBrowsingStateAndHandBackToARegularTab";
const signals = privacy + "/testPageSeesOnlyTheSelectedPrivacySignalsAtDocumentStart";
const navigation = privacy + "/testGoogleCookieIsAvailableToTheNextRegularSearchTab";
const savedException = privacy + "/testSavedExceptionTurnsOffBuiltInRulesOnlyOnItsSiteAfterLaunch";
const hostedSmoke = [launch, held, privateTabs, navigation];
const uiSmoke = [...address, tabs, settings];
const phoneSmoke = [held, ...address, shortRail];
const shared = [...hostedSmoke, ...address, tabs, website];
const viewport = journey("Viewport", "testScrollingDownTucksTheToolbarsAndScrollingUpReturnsThem");
const listen = journey("PageTools", "testListeningMakesRoomOnTheSideToolbar");
const screenshot = journey("PageTools", "testFullPageScreenshotOpensShareSheet");
const toolbarScreenshot = journey("PageTools", "testToolbarScreenshotWaitsForAPageAndOpensTheShareSheet");
const moreMarkup = journey("PageTools", "testMoreToolbarButtonsOpensMarkup");
const readingVoice = journey("Settings", "testListenVoiceCanFollowSystemSpeech");
const toolbarPractice = journey("Settings", "testUpgradeHighlightsOfferIsolatedToolbarPractice");
const replayHighlights = journey("Settings", "testAboutReplaysThisReleasesHighlights");
const toolbarHighlight = journey("Settings", "testToolbarHighlightKeepsChosenActionInMore");
const screenshotHighlight = journey("Settings", "testScreenshotHighlightShowsThePageMenuRoute");
const notificationsHighlight = journey("Settings", "testNotificationsHighlightEditsTheSettingsDuration");
const aboveHelp = journey("Settings", "testSettingHelpPointsDownWhenThereIsRoomAbove");
const privacyHelp = journey("Settings", "testPrivacyHelpLeavesTheSwitchUnchanged");
const closeHelp = journey("Settings", "testCloseHelpStaysVisibleWhenReadingLargeText");
const blockedPopUps = journey("Address", "testBlockedPopUpsShareOneNoticeAndRemainInConnectionAfterDismissal");
const unrecordedHighlight = journey("Settings", "testUnrecordedSitesHighlightPracticesWithoutChangingTheList");
const contextualHighlight = journey("Settings", "testContextualHighlightOffersTheSharedSetting");
const buttonChoices = journey("Settings", "testContextualButtonsKeepChoicesForEachContext");
const readerToolbar = journey("PageTools", "testReaderAndListeningShareTheSideToolbar");
const overflow = journey("EdgeToolbar", "testSavedOverflowOpensItsToolbarAction");
const contextual = journey("PageTools", "testDisablingContextualButtonsLeavesListeningInThePageMenu");
const editingInReader = journey("EdgeToolbar", "testEditingInReaderShowsTheUsualButtonsAndMore");
const manageProfiles = journey("Settings", "testManageProfilesFromSettings");
const quickProfiles = [journey("EdgeToolbar", "testSideToolbarSwitchesProfileInPlace"),
  journey("EdgeToolbar", "testProfileGearOpensProfileSettingsAndRemovalUsesTheToolbar"),
  journey("Settings", "testEditProfileSymbolAndShowItInTheAddressBar")];
const returningProfile = journey("EdgeToolbar", "testReturningToLoadedProfileShowsTheDocumentEvenAfterReload");
const websiteProfile = journey("Settings", "testWebsiteProfileAsksBeforeLeavingThePage");
const profileRouting = [websiteProfile, journey("Settings", "testOpeningAnAssignedLinkHerePreservesBackHistory"),
  session + "/testSavedWebsiteRoutesOverrideFocusAfterColdLaunch",
  session + "/testKeepingSearchInProfileRecordsItOnlyAfterConsent",
  session + "/testLockedWindowRoutesIncomingAddressOnlyAfterUnlock",
  session + "/testFocusEndingDuringAuthenticationKeepsTheOriginalDefault",
  session + "/testFocusChangesOnlyNewBrowsingAndRestoresEachWindowDefault",
  session + "/testWebsiteAssignmentSurvivesRestartButNeverReroutesPrivateOrExplicitLoads",
  session + "/testFocusLeavesFormAndRedirectInOriginAndHandsOffOnlyTheNewAddress"];
const profilePages = [session + "/testSelectedProfileCanOpenItsFirstPageBeforeAnotherSceneActivation",
  session + "/testSwitchingBackCompletesTheFirstPageAlreadyInFlight"];
// The page and the controls share the room a host pill at the top takes from a site's header.
const hostPill = [journey("EdgeToolbar", "testHiddenToolbarsLeaveTheHostPillAboveASitesHeader"),
  session + "/testAHostPillHoldsAFixedHeaderBelowItInALowerPaneUntilTapped"];
const statusRow = journey("EdgeToolbar", "testTopAddressTakesTheRowOfAHiddenStatusBarOnAnIPad");
const chrome = [...shared, statusRow, ...quickProfiles, rail, viewport, ...hostPill, listen, overflow, contextual, readerToolbar, editingInReader, toolbarZoom,
  toolbarScreenshot, moreMarkup];
const cookies = [session + "/testNoBundledRuleAcceptsOptionalCookies", session + "/testBannerWithOnlyACurrentRuleSavesOnlyRequiredCookies",
  session + "/testBannerWithACategoryItsRuleDoesNotKnowIsLeftOpen",
  session + "/testOneTrustSavesOnlyRequiredCookies", session + "/testChefCookieKeepsProfilingOff",
  session + "/testTrustArcPanelSavesOnlyRequiredCookiesAndUncoversTheForm",
  session + "/testDataGrailBannerSavesOnlyRequiredCookies", session + "/testDataGrailOptOutNoticeClosesWithTheSavedChoice",
  session + "/testDataGrailOptOutNoticeStaysOpenWithoutASavedChoice",
  session + "/testDisablingCookieAnswersRemovesTheScriptOnNextNavigation"];
const darkPages = [session + "/testLiveSchemeObservationInEitherScriptOrder",
  session + "/testPrivateDarkPageReevaluatesLateStylesAndAppearance", privacy + "/testTurningOffDarkPagesRemovesAnOutstandingPreload",
  session + "/testTheEdgesContinueAWebAppsOwnScreenWithDarkPagesOn",
  session + "/testTheStripUnderTheControlsContinuesASlantedGradientFromSideToSide"];
const filters = [privacy + "/testFreshInstallCompilesBundledFiltersOffline",
  privacy + "/testLocalRulesReachFirstAndLazyPagesAndFollowSiteAndPrivateSettings",
  privacy + "/testAdOptOutKeepsTrackersBlockedWithoutWaitingForCompilation"];
const library = journey("Library", "testHistoryFromEmptyOverviewSettingsShowsTheChosenPage");
const typing = journey("Address", "testTypingReplacesOnlyTheCompletedAddressSuffix");
const filledSearch = journey("Address", "testFillingInASearchContinuesTypingAtItsEnd");
const wrappedAddress = journey("Address", "testReturnOpensTheAddressEditedOnAWrappedLine");
const addressNavigation = [journey("Address", "testPageRedirectPreservesTheAddressEditAndSelectedCompletion"),
  journey("StartPage", "testOpeningAFavoriteEndsAddressEditing")];
const link = hosted + "/LinkConsentTests/testTappedLinkIsCleanedBeforeTheFirstRequest";
const incomingLink = hosted + "/LinkConsentTests/testALinkFromAnotherAppGoesToItsSitesApp";

const reader = ["testReaderChoosesAnInstalledFont", "testReaderExplainsWhenThePageHasNoArticle", "testLeavingReaderRestoresTheOriginalPageScrollPosition",
  "testWebsiteReaderOpensArticlesOnTheNextVisit"].map(name => journey("PageTools", name));
const owners = {
  XenonApp: [...hostedSmoke, ...uiSmoke, returningProfile],
  "Browser/PageOutput": [screenshot, toolbarScreenshot, moreMarkup, pageAttachment, panelAttachment,
    journey("PageTools", "testScreenshotOfAPanelPageExplainsTheVisibleAreaBeforeSharing"),
    journey("PageTools", "testScreenshotOfAPanelPageSharesItAndKeepsThePlaceInThePanel"), ...["FullPageScreenshotKeepsOneCopyOfEachBandInTheSplitTab",
    "ScreenshotOfAPageScrollingInAPanelHoldsAllOfThePanel", "ScreenshotOfAPageScrollingInAFrameHoldsAllOfTheFrame",
    "CancellingAPanelScreenshotReturnsThePageWhileWebKitIsHeld", "ScreenshotOfAPanelThatCannotOpenUpSaysOnlyTheVisibleAreaWasCaptured", "ASmallScrollingBoxDoesNotInterruptAScreenshot",
    "PrivateLockCancelsPendingScreenshotEvenAfterUnlock", "OversizedPageRefusesScreenshotWithoutSharingAPartialImage",
    "PrivateLockDismissesMarkup", "PrivateLockDismissesExport", "MarkupSavedFromQuickLooksFileQueueOffersTheEditedPDF"].map(name => session + "/test" + name)],
  "UI/ReaderAppearance": reader,
  "Browser/SpokenArticle": [listen, readingVoice, journey("PageTools", "testListenRetryClearsTheUnavailableNoticeOnTheSamePage"),
    session + "/testAbandonedListenRetryDoesNotRestoreThePreviousFailure",
    session + "/testListenToPagePrefersInstalledHighQualityVoicesInTheSpeechLanguage",
    session + "/testOnlyTheFirstListenWithoutAnInstalledVoiceOffersSettings"],
  "Browser/CookieAnswers": cookies,
  "Browser/DarkPages": darkPages,
  "Browser/FilterLists": filters,
  "Browser/AppLinks": [link, incomingLink, session + "/testIncomingAddressStaysPublicAndPreservesItsScheme"],
  "Browser/Downloads": [hosted + "/DownloadStoreTests", journey("PageTools", "testInterruptedDownloadOffersRetryAndReplacesTheFailure")],
  "Browser/BrowserHaptics": [journey("Settings", "testHapticStrengthPersistsWhenOpenedFromSearch")],
  "Browser/BrowserStore": [...shared, ...profilePages],
  "UI/ProfileSettings": [websiteProfile, manageProfiles, ...quickProfiles,
    hosted + "/SiteIconLifecycleTests/testOnlyTheCurrentFavoritePhotoCanFinishEditing"],
  "Browser/BrowserProfiles": [...profilePages, ...profileRouting, returningProfile, journey("EdgeToolbar", "testFirstAddressLoadsAfterSwitchingIntoAProfile"),
    session + "/testHighlightsWaitForOneRegularWindowAndSurviveInterruption",
    session + "/testProfileLockRejectsCancelledAndStaleSwitchesAndProtectsOtherWindows",
    manageProfiles,
    session + "/testProfileUpgradeKeepsLegacySlotsAndReassignsOnlyOneWindow",
    session + "/testProfileSyncResumesOnlyTheBoundAccountAndRejectsLateCheckpoints",
    session + "/testDownloadInventoriesAndAppearanceStayWithTheirProfile",
    session + "/testOnlyOriginalProfileHandlesUnscopedSystemActivity", ...systemCopies,
    hosted + "/BrowserRetentionTests/testProfilesKeepSameOriginSignInsAndStorageAcrossReconnection"],
  "Browser/DiagnosticLog": ["LeavesOutSessionTokensAndPrivateAddresses", "KeepsItsNewest400Entries"]
    .map(name => session + "/testDiagnosticTrace" + name),
  "Browser/KagiSession": [session + "/testTheKagiSessionTokenStaysInThisDevicesKeychain",
    session + "/testSessionSettingStaysOutOfPublicAndSavedAddresses"],
  "Browser/SystemLibrary": [session + "/testOnlyOriginalProfileHandlesUnscopedSystemActivity", ...systemCopies],
  // A History row with no tab open creates the web view, so WebKit launches its page process at the load.
  "Browser/BrowserTab": [...shared, ...addressNavigation, library, session + "/testPopUpRecoveryFollowsTheMainDocumentSandboxThroughHistory",
    session + "/testFoldingReloadsAPageWhoseProcessEndedOnceWithoutAnotherVisit", session + "/testFoldingNeverSendsAFormAgain",
    session + "/testPopUpOpenDiscardsALateAppReplyAfterNavigation",
    journey("Xenon", "testAutomaticPopUpWaitsForOpenInPrivateTab"), journey("Xenon", "testTappedLinksAndSignInWindowsOpenWithoutAPrompt"),
    ...siteLocation, ...serverSignIn],
  "Browser/BrowserWebView": [...shared, viewport, ...hostPill, returningProfile],
  "UI/BrowserRootView": [...chrome, journey("Settings", "testReportNotificationOpensDetailsWithNoOpenTabs")],
  "UI/BrowserChrome": [...chrome, typing, filledSearch, wrappedAddress, ...addressNavigation, session + "/testTheRestingAddressStaysInSightInTheStatusBand"],
  "UI/BrowserNotices": [held, crashReview, blockedPopUps, notificationsHighlight, journey("PageTools", "testReaderExplainsWhenThePageHasNoArticle"),
    journey("TabOverview", "testPageNoticesStayCenteredAboveTheAddressWithASideRail"),
    journey("TabOverview", "testUndoCloseStaysUsableBesideAnUnexpectedCloseNotice")],
  "UI/SettingsView": [manageProfiles, ...quickProfiles, ...holidays, notificationsHighlight, replayHighlights, journey("Settings", "testUnrecordedSitesEditor"), launch, settings, search, website, overflow, readingVoice, contextual, buttonChoices,
    aboveHelp, privacyHelp, closeHelp,
    session + "/testSkySheetShowsRowsBelowTheSafeArea",
    journey("Library", "testBookmarkEditorFromSettingsNeedsNoOpenTab"),
    journey("Settings", "testBackgroundChoicesOpenWhileReorderingStartSections"),
    journey("StartPage", "testTheStartPageShowsTheSectionsChosenForIt"),
    journey("Settings", "testFeedbackPageLeadsWithSendFeedbackWithoutFollowing"),
    journey("Settings", "testFeedbackPageKeepsAlwaysFollowAndMovesAlertsToNotifications"),
    journey("Settings", "testReportNotificationChoicesStayIndependent")],
  "UI/OpenLinksInApps": [link, settings],
  // Returning to a scrolled start page crosses the overview's previews of a large favorites library.
  "UI/NewTabView": [launch, topAddress,
    hosted + "/SupportStoreTests/testEveryTenthRegularSleighIsTheGrinchRegardlessOfPrivateFlights",
    ...["testTheStartPageShowsTheSectionsChosenForIt", "testReturningFromTheNextTabKeepsTheStartPagePosition"]
    .map(name => journey("StartPage", name)), typing],
  "UI/PageErrorView": [journey("Address", "testErrorMessageStaysClearOfTheSideToolbar"), journey("Address", "testEditingAFailedDestinationKeepsTheAttemptedAddress")],
  "UI/ConnectionPanel": [blockedPopUps, session + "/testConnectionPanelReadsAndClearsTheTabsOwnSiteDataAndClosesOnNavigation", journey("Address", "testLockAndPageMenuOpenTheConnectionPanelForAnInsecurePage"), connectionZoom],
  "UI/AddressSuggestionsPage": [...suggestions, typing, filledSearch, journey("Address", "testPrivateAddressSuggestionsOmitRegularVisits")],
  // TabPan also serves the walkthrough practice and the toolbar tray in the What’s New sheet.
  "UI/TabOverview": [manageProfiles, ...quickProfiles, held, tabs, journey("TabOverview", "testTabActionsCanSelectAndCloseAStackCard"),
    journey("TabOverview", "testStackBrowsesSidewaysAndClosesTheCenteredTabUpward"), ...address,
    journey("Settings", "testWalkthroughEssentialsKeepPracticeGesturesOnTheirPage"), toolbarPractice],
  "UI/LibraryView": [library, journey("Library", "testLibraryFilterClosesWithoutDiscardingTheQuery"), journey("PageTools", "testReadingOfflineAfterOriginStops")],
  "UI/ToolbarEditor": [...quickProfiles, rail, search, editingInReader, toolbarPractice,
    journey("EdgeToolbar", "testTapToAddAndRemoveToolbarButton"), journey("EdgeToolbar", "testKeepAnExtraButtonInMoreFromTheHandle"),
    journey("EdgeToolbar", "testToolbarTrayScrollsFromAButtonWithoutAddingIt")],
  "UI/BrowserWalkthrough": ["EssentialsKeepPracticeGesturesOnTheirPage", "PowerFeaturesPageOnFromYoureSet",
    "TabLayoutCarriesIntoSettings", "ReplaysFromAboutAndEditsLiveSettings"].map(name => journey("Settings", "testWalkthrough" + name))
    .concat(resizeHighlight, toolbarHighlight, contextualHighlight, unrecordedHighlight, screenshotHighlight, notificationsHighlight)
    .concat(["testSkippedWalkthroughStaysClosedAfterRelaunch", "testWelcomeCookieChoiceCarriesIntoPrivacySettings",
      "testHighlightsPageBySwipeAndSideTap"].map(name => journey("Settings", name))),
  "UI/ShieldsPanel": [...filters, ...siteLocation, websiteProfile, website, siteZoom, toolbarZoom, connectionZoom, journey("Settings", "testWebsiteSettingsExcludesTheCurrentSite")],
  "UI/PrivateLock": [...shared, journey("Settings", "testUnrecordedSitesLockHidesTheEditor"),
    session + "/testUnrecordedSitesLockRejectsLateRepliesAndGuardsRemoval",
    session + "/testAnOwnerAnswerFromBeforeBackgroundingCannotUnlockPrivateTabs"],
  // A page tapped as the address covers fade out (XenonTheme.fade) proves the covers stop taking touches.
  "UI/XenonTheme": [...holidays, artwork,
    hosted + "/SupportStoreTests/testPrivateDefaultHasItsOwnColorsWithoutASubscription",
    hosted + "/SupportStoreTests/testFrostRequiresSustainedSnowAndThawsBeforeAnotherBuildUp",
    hosted + "/SupportStoreTests/testSnowStartsAboveThePageAndRespectsTheSelectedAmount",
    hosted + "/SupportStoreTests/testFallingSnowCoversOneOrTwoPixelsAtEachScreenScale",
    hosted + "/SupportStoreTests/testSnowOnlyPilesWhereFlakesActuallyLandOnTheRoundRail",
    hosted + "/SupportStoreTests/testLiftedSnowCanLandBackOnTheSameSurface",
    hosted + "/SupportStoreTests/testOverflowAndTiltStayAboveTheControlUntilClearOfItsEdge",
    hosted + "/SupportStoreTests/testMovingTheRailLeavesSnowToFallOntoAnotherControl",
    journey("Viewport", "testDraggingTheButtonPillMovesItToTheOtherEdge"),
    journey("StartPage", "testStartPageKeepsItsAlignmentWhileScrollingPastTheToolbar"),
    journey("TabOverview", "testSwipingTheTabOverviewMovesBetweenThePrivateAndTheRegularTabs"),
    hosted + "/SupportStoreTests/testSmallTiltsLeaveDepositsInPlaceAndStrongerTiltsReleasePatches",
    hosted + "/SupportStoreTests/testPackedMiddleHoldsTogetherAndStopsWhenThePhoneLevels",
    hosted + "/SupportStoreTests/testNewSnowCompactsInsteadOfDrainingAcrossALevelShelf",
    hosted + "/SupportStoreTests/testSustainedTiltSlidesSnowOffWithoutAShake",
    hosted + "/SupportStoreTests/testDepositsStayInRowCoordinatesThroughoutScrollAndBounce",
    hosted + "/SupportStoreTests/testViewAlignedGravityStaysVerticalOnBothLandscapeDisplays",
    hosted + "/SupportStoreTests/testSnowPausesWithoutLosingItsOwnerWhenTheSceneIsInterrupted",
    hosted + "/SupportStoreTests/testScrollingUpCollectsCrossedFlakesWithoutThrowingOrCarryingAirborneSnow",
    hosted + "/SupportStoreTests/testChristmasUsesLocalMidnightAndBothHolidayPreferences",
    hosted + "/SupportStoreTests/testChoosingAThemeAtChristmasOptsOutOfChristmasOnly",
    session + "/testSkySheetColorsThePresentationBelowItsContent", settings, journey("Settings", "testSwipingBackFromSupportReturnsToLockedTheme"),
    journey("Xenon", "testRevealedPasswordInRegularTab")],
  "Browser/FeedbackConfiguration": reportJourneys,
  "UI/FeedbackSheet": [...reportJourneys, website, ...feedbackImages, crashReview, journey("EdgeToolbar", "testPrivatePageReportOffersTheAddressAndCanOmitIt"),
    journey("EdgeToolbar", "testPrivatePageCanResumeAnOlderReportWithoutAddingTheCurrentAddress"),
    journey("Settings", "testFeedbackPageLeadsWithSendFeedbackWithoutFollowing"), journey("Settings", "testGeneralFeedbackLetsYouOptOutOfTriage")],
  SupportStore: [hosted + "/SupportStoreTests", journey("Settings", "testLockedBrowserThemeOpensSupportWithoutSelectingIt")],
};
// The extensions share BrowserEntry with the app, so the smoke tests below still run. No test hosts the widget itself.
const shareActions = ["testShareActionsSaveTheSharedLinkInAReceipt", "testShareActionsRefuseAnythingButOneWebLink",
  "testAShareWithNoLinkSaysSoBeforeItCloses", "testClosingTheShareSheetDiscardsAReceiptXenonNeverOpened"]
  .map(name => session + "/" + name);
const integrations = {
  ActionController: shareActions,
  BrowserEntry: [session + "/testShareActionsAcceptOneWebLinkOrTextThatMayHoldOne", ...shareActions, ...systemCopies],
  Widgets: systemCopies,
  Controls: [session + "/testControlCenterButtonsOpenTheirDestinationAndNoOther"],
};
const core = {
  Acknowledgements: [], AppIcons: [], CertificateSummary: [], DefaultBrowser: [], FeedbackRelay: reportJourneys, FeedbackReports: reportJourneys, Feedback: [...reportJourneys, ...feedbackImages, crashReview],
  NavigationFailure: [], PageColour: [], PageTools: reader, ReleaseNotes: [], WellKnownSites: [],
  AppLinks: owners["Browser/AppLinks"], FilterLists: filters, Privacy: [signals, savedException, privateTabs, website],
  BrowserLayout: chrome, BrowserMenus: [settings, search, rail, replayHighlights], AddressResolution: suggestions,
  PublicSuffixList: [signals, navigation], AdultSiteList: [session + "/testAutomaticAdultSiteExclusionIsOptInAndUsesUnrecordedChokepoint"],
  LibraryModels: shared, TabSets: [session + "/testRestoresAllRegularTabsAndKeepsTheFrontTab", tabs],
  ReleaseHighlights: [toolbarPractice, replayHighlights, session + "/testHighlightsWaitForOneRegularWindowAndSurviveInterruption", toolbarHighlight, contextualHighlight, unrecordedHighlight, screenshotHighlight, notificationsHighlight,
    journey("Settings", "testHighlightsPageBySwipeAndSideTap")],
  SiteIcons: [hosted + "/SiteIconLifecycleTests"],
};
// Some files contain a Swift Testing suite and a differently named iOS XCTestCase.
const hostedTests = new Map(["AcknowledgementsTests", "AddressResolutionTests", "AppIconsTests", "BrowserPrivacyTests",
  "BrowserRetentionTests", "DownloadStoreTests", "FeedbackTests", "PageToolsTests", "SupportStoreTests"].map(name => [name, name]));
hostedTests.set("AppLinksTests", "LinkConsentTests");
hostedTests.set("SiteIconsTests", "SiteIconLifecycleTests");
hostedTests.set("LibraryModelsTests", "SnapshotOrderingTests");
const packageTests = new Set(["AdultSiteList", "BrowserLayout", "BrowserMenus", "CertificateSummary", "DefaultBrowser",
  "FilterList", "NavigationFailure", "PageColour", "Privacy", "ReleaseNotes"].map(key => key + "Tests"));
const phoneOwners = new Set(["XenonApp", "Browser/BrowserStore", "Browser/BrowserWebView", "Browser/BrowserTab", "UI/BrowserRootView",
  "UI/BrowserChrome", "UI/TabOverview", "UI/AddressSuggestionsPage", "UI/ToolbarEditor", "BrowserLayout", "LibraryModels", "AddressResolution"]);

// Drop a child only when the parent selector really runs it.
function compact(ids) {
  const selected = [...ids];
  return selected.filter(id => !selected.some(parent => id.startsWith(parent + "/")));
}

// A session extension shares its XCTestCase with unrelated files. If an
// edit touches setup, expand only the extension when it is safe to enumerate.
function sessionFallback(file) {
  // The base class owns lifecycle and shared state for every extension.
  if (file === "BrowserSessionTests") return [session];
  const path = "Core/Tests/XenonCoreTests/" + file + ".swift";
  if (!existsSync(path)) return [session];
  const source = readFileSync(path, "utf8");
  const names = [...testMembers(source).methods.keys()].filter(key => key.startsWith("test"));
  if (!names.length || names.length !== source.match(/\bfunc test/g)?.length || source.includes("XCTSkip")) return [session];
  return names.map(name => session + "/" + name);
}

const isSession = name => /^(BrowserSession|Session\w+)Tests$/.test(name);
function testSuite(path) {
  const name = /^Core\/Tests\/XenonCoreTests\/(\w+)\.swift$/.exec(path)?.[1];
  return hostedTests.has(name) || isSession(name) ? name : /^UITests\/(\w+UITests)\.swift$/.exec(path)?.[1];
}

function testOwner(name) {
  if (isSession(name)) return session;
  return hostedTests.has(name) ? hosted + "/" + hostedTests.get(name) : ui + "/" + name;
}

const converterInput = path => path.startsWith("Core/AdblockFFI/") || path === "rust-toolchain.toml";
const packageInput = path => converterInput(path) || path.startsWith("Core/") || path === "Package.swift" || path === "Package.resolved" || path.startsWith("patches/");
// What the icon and bundle script tests read, and what can change the compiled app icons.
const bundleInput = path => path.startsWith("XenonApp/Resources/") || path === "project.yml" ||
  /^scripts\/(actool$|app-icon|third-party|check-filter-catalog)/.test(path);

// `unaffected` says whether a UI test of a changed file's list is known not to run the change (ui-test-coverage.mjs).
export function plan(paths, methods = new Map(), unaffected = () => false) {
  const chosen = new Set();
  const phoneMethods = new Set();
  const checks = new Set(paths.filter(path =>
    ["scripts/check-responsiveness.mjs", "scripts/third-party.test.mjs", "scripts/app-icon-bitmaps.test.mjs"].includes(path)));
  let native = false, fallback;
  const add = ids => ids.forEach(id => chosen.add(id));
  const onPhone = ids => ids.forEach(id => phoneMethods.add(id));
  for (const entry of select(routes, paths).paths) {
    if (!entry.suites.includes("ios")) continue;
    const path = entry.path;
    if (checks.has(path)) continue;
    // Suite infrastructure may select all of hosted CI without changing any native binaries.
    if (entry.rule !== null && (path.startsWith(".github/") ||
        [".node-version", "package.json", "XenonApp/AGENTS.md", "scripts/xenon-tests.mjs", "scripts/ui-test-coverage.mjs",
          "scripts/app-size.mjs"].includes(path))) continue;
    native = true;
    // Every surface can draw this artwork, so the smoke tests below still run.
    if (path.startsWith("XenonApp/Resources/Assets.xcassets/")) add([artwork, ...holidays]);
    // The manifest also bundles other packages, so it keeps the smoke tests too.
    if (path === "scripts/third-party.json") add(filters);
    if (path === "patches/darkreader.patch") add(darkPages);
    add(integrations[/^Config\/Integrations\/(\w+)\.swift$/.exec(path)?.[1]] ?? []);
    const app = /^XenonApp\/(.+)\.swift$/.exec(path)?.[1];
    const model = /^Core\/Sources\/XenonCore\/(\w+)\.swift$/.exec(path)?.[1];
    const suite = /^Core\/Tests\/XenonCoreTests\/(\w+)\.swift$/.exec(path)?.[1];
    const feature = app ?? model;
    if (converterInput(path)) {
      add(filters);
    } else if (["scripts/release-notes.mjs", "scripts/lib/cli.mjs"].includes(path)) {
      // Every simulator build bundles the sample notes it writes.
      add([hosted + "/FeedbackTests/testInstalledFixMatchesEachDeviceOnceAcrossReceiptsAndOfflineRestart",
        journey("Settings", "testInstalledFixNoticeOpensTheChangeWithoutAlerts")]);
    } else if (path === "XenonApp/Resources/Acknowledgements.json") {
      add([hosted + "/AcknowledgementsTests", journey("Settings", "testAcknowledgementsCreditAComponentWithItsLicence")]);
    } else if (feature && Object.hasOwn(app ? owners : core, feature)) {
      const affected = (ids, phone) => ids.filter(id => !id.startsWith(ui + "/") || !unaffected(path, id, phone));
      add(affected((app ? owners : core)[feature], false));
      if (phoneOwners.has(feature)) onPhone(affected(phoneSmoke, true));
      if (["Browser/BrowserWebView", "UI/BrowserChrome", "BrowserLayout", "PageTools"].includes(feature)) onPhone(affected(webFields, true));
    } else if (path.startsWith("UITests/")) {
      const name = /^UITests\/(\w+UITests)\.swift$/.exec(path)?.[1];
      const ids = methods.get(path);
      if (!ids && (!name || name === "BrowserUITests")) {
        add(uiSmoke);
        onPhone(address);
        continue;
      }
      for (const id of ids ?? [ui + "/" + name]) {
        if (!phoneOnly.includes(id)) chosen.add(id);
        onPhone(phone.filter(test => test === id || test.startsWith(id + "/")));
      }
    } else if (suite && isSession(suite)) {
      const ids = methods.get(path) ?? sessionFallback(suite);
      add(ids);
      if (["SessionLaunchTests", "SessionViewportTests", "SessionTabTests"].includes(suite)) {
        onPhone(ids.includes(session) ? [session] : methods.get(path) ?? phoneSmoke);
      }
    } else if (suite === "BrowserFixture") {
      add(hostedSmoke);
    } else if (hostedTests.has(suite)) {
      add(methods.get(path) ?? [testOwner(suite)]);
    } else if (!packageTests.has(suite)) {
      // Never discard explicit proof from another path, even for unknown inputs.
      fallback ??= path;
      add(hostedSmoke);
      add(uiSmoke);
      onPhone(phoneSmoke);
    }
  }
  onPhone([...reportJourneys, websiteProfile, returningProfile, topAddress, wrappedAddress, resizeHighlight, screenshot, screenshotHighlight, notificationsHighlight,
    aboveHelp, privacyHelp, closeHelp, blockedPopUps, ...feedbackImages, crashReview, siteZoom, connectionZoom].filter(id => chosen.has(id)));
  const result = { native, pad: compact(chosen), handset: compact(phoneMethods) };
  if (paths.some(packageInput)) result.swift = true;
  if (fallback) result.fallback = fallback;
  if (native) checks.delete("scripts/check-responsiveness.mjs");
  if (checks.size) result.checks = [...checks];
  return result;
}

function uiSources() {
  return readdirSync("UITests", { recursive: true }).filter(file => file.endsWith(".swift")).sort()
    .map(file => [file, readFileSync(join("UITests", file), "utf8")]);
}

// A parameter's default value can be a closure or a call, whose own brackets come in pairs.
const closure = String.raw`\{(?:[^{}]|\{[^{}]*\})*\}`;
const call = String.raw`\((?:[^(){}]|\([^()]*\)|${closure})*\)`;
const parameters = String.raw`\((?:[^(){}]|${closure}|${call})*\)`;
const member = new RegExp(String.raw`^    (?:@MainActor )?(?:private )?func (\w+)${parameters}[^{}]*` +
  String.raw`\{(?:[^\n]*\}|\n[\s\S]*?^    \})$`, "gm");
// Only extract ordinary members in the suite's four-space layout. Lifecycle
// overrides, properties and unfamiliar declarations stay in the fixture.
function testMembers(text) {
  const methods = new Map();
  const fixture = text.replace(member, (source, method) => {
    if (methods.has(method) || /^(setUp|tearDown)/.test(method)) return source;
    if (method.startsWith("test") && !/func test\w+\(\)/.test(source)) return source;
    methods.set(method, source);
    return "";
  });
  const layout = fixture.replace(/^\s*\/\/.*$/gm, "").replace(/^\s*\n/gm, "");
  return { methods, fixture, layout };
}

// Follow helper references through other helpers, even when a caller's file
// didn't change. A reference outside a method can affect every test in scope.
function callers({ methods, layout }, changed) {
  const affected = new Set(changed);
  // Interpolations can contain nested quotes and use raw-string delimiters.
  // Keep those lines intact so stripping a literal never hides a caller.
  const references = source => source.split("\n").map(line =>
    /\\#*\(/.test(line) ? line : line.replace(/"(?:\\.|[^"\\])*"|\/\/.*/g, " ")).join("\n");
  const outside = references(layout);
  const bodies = [...methods].map(([key, source]) => [key, references(source)]);
  // Set iteration visits newly discovered callers and terminates even for cycles.
  for (const method of affected) {
    const reference = new RegExp("\\b" + method + "\\b");
    if (reference.test(outside)) return;
    for (const [key, source] of bodies) {
      if (!affected.has(key) && reference.test(source)) affected.add(key);
    }
  }
  return affected;
}

export function changedMethods(name, before, after, files = []) {
  const first = testMembers(before), last = testMembers(after);
  if (first.layout !== last.layout) return;
  const changed = [...new Set([...first.methods.keys(), ...last.methods.keys()])]
    .filter(key => first.methods.get(key) !== last.methods.get(key));
  const affected = callers(last, changed);
  if (!affected?.size) return;
  // A method selected alone must execute. Keep the suite when the changed
  // hosted method can skip, even through a helper (e.g. a legacy viewport).
  if ((isSession(name) || hostedTests.has(name)) && after.includes("XCTSkip")) {
    const gates = [...last.methods].filter(([, body]) => body.includes("XCTSkip")).map(([key]) => key);
    const gated = callers(last, gates);
    if (!gates.length || !gated || [...affected].some(key => gated.has(key))) return;
  }
  const selected = new Set();
  const representatives = new Map();
  let leftOut = false;
  function addTests(suite, members, users) {
    const duoOnly = callers(members, [...members.methods].filter(([, body]) => body.includes(duoCover)).map(([key]) => key));
    for (const [method, body] of members.methods) {
      if (!method.startsWith("test") || !users.has(method)) continue;
      const id = testOwner(suite) + "/" + method;
      if (duoOnly?.has(method)) {
        leftOut = true;
        console.log("Not run on the iPad or iPhone. Run it on a Duo: XENON_IPHONE=<Duo simulator ID> pnpm test:phone " + id);
        continue;
      }
      selected.add(id);
      // Prefer an ordinary journey over one that requires a special screen size.
      if (!body.includes("XCTSkip") && !representatives.has(suite)) representatives.set(suite, id);
    }
  }
  if (name === "BrowserUITests") {
    for (const [file, source] of files) {
      if (file === "BrowserUITests.swift") continue;
      const suite = /^(\w+UITests)\.swift$/.exec(file)?.[1];
      if (!suite || !source.includes("class " + suite + ": BrowserUITests")) return;
      const members = testMembers(source);
      const users = callers(members, affected);
      if (!users) return;
      addTests(suite, members, users);
    }
  } else {
    addTests(name, last, affected);
  }
  // A common helper can reach nearly every class. Sample two distinct
  // classes in stable file order plus phone journeys. Direct edits are
  // always unioned separately by plan().
  if (name === "BrowserUITests" && selected.size > 8) {
    const sample = new Set([...representatives.values()].slice(0, 2));
    for (const id of phone) if (selected.has(id)) sample.add(id);
    if (sample.size) return [...sample];
  }
  if (selected.size || leftOut) return [...selected];
}

// A checkout is compared with its merge base on main, uncommitted work included. CI names the base commit instead.
function changedPlan(from) {
  const git = gitIn(process.cwd());
  const base = from ?? git(["merge-base", "origin/main", "HEAD"]).trim();
  const paths = [
    git(["diff", "--no-renames", "--name-only", "-z", base, "--"]),
    from ? "" : git(["ls-files", "--others", "--exclude-standard", "-z"]),
  ].join("").split("\0").filter(Boolean);
  const methods = new Map();
  for (const path of paths) {
    const name = testSuite(path);
    if (!name || !existsSync(path) || !git(["ls-tree", base, "--", path])) continue;
    const ids = changedMethods(name, git(["show", base + ":" + path]), readFileSync(path, "utf8"),
      name === "BrowserUITests" ? uiSources() : []);
    if (ids) methods.set(path, ids);
  }
  const changed = paths.map(path => path.startsWith("UITests/") && !existsSync(path) ? "UITests/" : path);
  const listed = plan(changed, methods);
  // Only a checkout and the merge queue leave tests out. Main still runs everything after them, but nothing runs after
  // a release.
  if (from && from !== "HEAD^1") return listed;
  let maps, unaffected;
  const selection = plan(changed, methods, (...test) => {
    maps ??= recordedMaps(git);
    return (unaffected ??= unaffectedBy(maps, git, base))(...test);
  });
  const left = [...listed.pad.filter(id => !selection.pad.includes(id)),
    ...listed.handset.filter(id => !selection.handset.includes(id)).map(id => id + " (iPhone)")];
  if (left.length) {
    console.log("Left out " + left.length + " UI tests that ran none of the changed code when main recorded them at " +
      [...new Set(maps.map(({ commit }) => commit.slice(0, 8)))].join(", ") + ":\n  " + left.join("\n  "));
  }
  return selection;
}

// A release also repeats the tests that main left failing (release-tests.mjs). One that was renamed or removed since
// then cannot run, and the change that did it already selects the tests of its file.
function withFailed(selection, failed) {
  const sources = target => {
    const directory = target === ui ? "UITests" : "Core/Tests/XenonCoreTests";
    return readdirSync(directory, { recursive: true }).filter(file => file.endsWith(".swift"))
      .map(file => readFileSync(join(directory, file), "utf8"));
  };
  const remaining = failed.filter(({ id }) => {
    const [target, suite, method] = id.replace(/\(.*/, "").split("/");
    return sources(target).some(text => new RegExp(`\\b${RegExp.escape(suite)}\\b`).test(text) && text.includes(`func ${method}(`));
  });
  const add = (ids, onPhone) => compact(new Set([...ids, ...remaining.filter(({ phone }) => phone === onPhone).map(({ id }) => id)]));
  return { ...selection, pad: add(selection.pad, false), handset: add(selection.handset, true) };
}

// Parameterized Swift Testing cases put their diagnostics under the failing argument.
function failureMessages(nodes = []) {
  return nodes.flatMap(node => node.nodeType === "Failure Message" ? [node.name] : failureMessages(node.children));
}

export function cases(nodes) {
  return nodes.flatMap(node => {
    if (node.nodeType !== "Test Case") return cases(node.children ?? []);
    if (!node.nodeIdentifierURL) {
      throw new Error([node.name ?? "Missing test identifier", ...failureMessages(node.children)].join(": "));
    }
    // URLs retain the bundle and Swift Testing signature. Display names may be localized.
    const [, scheme, target, ...parts] = new URL(node.nodeIdentifierURL).pathname.split("/");
    if (scheme !== "Xenon" || !all.includes(target) || parts.length < 2) {
      throw new Error("Unexpected Xenon test identifier " + node.nodeIdentifierURL);
    }
    return [{
      id: decodeURIComponent([target, ...parts].join("/")),
      result: node.result, seconds: node.durationInSeconds,
      failures: failureMessages(node.children),
    }];
  });
}

function selectedCases(results, id) {
  return results.filter(test => test.id === id || test.id.startsWith(id + "/"));
}

// A retried method that now skips failed before reaching its device check: the skip is its outcome there.
export function verify(results, selection, retried = false) {
  const ran = ["Passed", "Failed", "Expected Failure", ...retried ? ["Skipped"] : []];
  for (const id of selection) {
    const matches = selectedCases(results, id);
    if (!matches.some(test => ran.includes(test.result))) {
      throw new Error("No test executed for " + id);
    }
  }
}

export function failedSelection(results) {
  const ids = [...new Set(results.filter(t => t.result === "Failed").map(t => t.id))];
  if (!ids.length) throw new Error("No failed test identifiers. Refusing an unfiltered run.");
  return ids;
}

function readBundle(path, allowRelaunch = false) {
  const { devices, testNodes } = JSON.parse(execFileSync("xcrun", ["xcresulttool", "get", "test-results", "tests", "--path", path],
    { encoding: "utf8", maxBuffer: 32 * 1024 * 1024 }));
  if (allowRelaunch && startupStall(testNodes)) return { devices, stalled: true };
  return { devices, tests: cases(testNodes) };
}

// Xcode reports a pre-test runner startup crash, signal, timeout or UI-testing initialization failure
// as a synthetic case under System Failures, sometimes without a symbolicated handleStalledWait: frame.
// It reports "server died" when CoreSimulator's SimLaunchHost crashes under the launch. launchd restarts that service,
// so the relaunch boots the simulator again. Any other install or launch error can be the build's own and fails.
// Require a single path down the entire tree so a partially executed suite never restarts.
function startupStall(nodes) {
  while (nodes?.length === 1) {
    const [node] = nodes;
    if (node.nodeType === "Test Suite" && node.name === "System Failures" && node.children?.length === 1) {
      const [issue] = node.children;
      return issue.nodeType === "Test Case" && !issue.nodeIdentifierURL && issue.result === "Failed"
        && failureMessages(issue.children).some(message =>
          /^(?:(?:The test runner (?:crashed|timed out)|Test crashed with signal \w+) while preparing to run tests|The test runner failed to initialize for UI testing)\b|^Failed to install or launch the test runner\b.*\(ipc\/mig\) server died\b/.test(message));
    }
    if (node.nodeType === "Test Case") return false;
    nodes = node.children;
  }
  return false;
}

function describe({ devices, tests }) {
  console.log(devices.map(d => d.modelName + " " + d.osVersion).join(", "));
  const counts = {};
  for (const { result } of tests) counts[result] = (counts[result] ?? 0) + 1;
  console.log(tests.length, "tests", counts);
  for (const t of tests.filter(t => t.result !== "Passed")) console.log(t.result, t.id, ...t.failures);
  for (const t of tests.filter(t => t.seconds != null).sort((a, b) => b.seconds - a.seconds).slice(0, 5)) {
    console.log(t.seconds.toFixed(2) + "s", t.id);
  }
}

// XCTest's own launch of the app failed before any app or test code ran. On hosted iPads testmanagerd has
// relayed a launched app's process ID over a minute late, while its background-priority RunningBoard queue
// waited for one of the runner's three CPUs (XEN-319). Report these apart from app and test stages.
const xctestLaunch = /^(?:Application '[\w.]+' does not have a process ID|Failed to terminate [\w.]+:\d+)/;

// Preserve call order rather than sorting randomly named result directories. Do not
// export raw failure messages, URLs or device identifiers in the triage artifact.
function testHistories(reports) {
  const rows = new Map();
  for (const { devices, tests, path } of reports) {
    if (devices.length !== 1) throw new Error("Compare single-device bundles only");
    const [{ modelName, osVersion }] = devices;
    for (const { id, result, seconds, failures = [] } of tests) {
      const key = JSON.stringify([modelName, osVersion, id]);
      const row = rows.get(key) ?? { modelName, osVersion, id, attempts: [] };
      const launch = result === "Failed" && failures.length && failures.every(message => xctestLaunch.test(message));
      row.attempts.push({ result, seconds, ...launch && { stage: "XCTest launch" } });
      // Kept off the artifact: only a slow attempt reads its bundle again.
      Object.defineProperty(row.attempts.at(-1), "bundle", { value: path });
      rows.set(key, row);
    }
  }
  return [...rows.values()];
}

// A mix of passes and failures warrants investigation. The inputs can span different commits.
export function recurring(reports) {
  return testHistories(reports).map(({ modelName, osVersion, id, attempts }) => ({
    test: [modelName, osVersion, id].join(" "), runs: attempts.length,
    failures: attempts.filter(a => a.result === "Failed").length,
    skips: attempts.filter(a => a.result === "Skipped").length,
  })).filter(row => row.runs > 1 && (row.failures || row.skips))
    .sort((a, b) => b.failures - a.failures || b.skips - a.skips);
}

// XCTest's launch of an app (ending the instance still running, attaching to the new one and waiting for it to go
// idle) took a median 10 s on hosted iPads (run 50548537991), and launching the system Settings app took as long as
// Xenon on a local iPad (XEN-337). Count each launch and terminate apart from the budget, which measures the test's own
// stages, from each step to the test's next one.
export function launchSeconds({ testRuns: [run] = [] }) {
  const steps = run?.activities ?? [];
  return steps.reduce((total, step, index) => /^(?:Open [\w.-]+|Terminate [\w.-]+:\d+)$/.test(step.title)
    && index + 1 < steps.length ? total + steps[index + 1].startTime - step.startTime : total, 0);
}

function launchTime(bundle, id) {
  // xcresulttool names an XCTest method by its class and signature, without the target.
  const test = id.split("/").slice(1).join("/") + "()";
  try {
    const activities = execFileSync("xcrun", ["xcresulttool", "get", "test-results", "activities", "--path", bundle,
      "--test-id", test], { encoding: "utf8", maxBuffer: 64 * 1024 * 1024, stdio: ["ignore", "pipe", "pipe"] });
    const seconds = launchSeconds(JSON.parse(activities));
    if (!Number.isFinite(seconds)) throw new Error("activity log has no step times");
    return Math.round(seconds * 10) / 10;
  } catch (error) {
    // The whole duration then counts against the budget.
    console.warn("::warning::No activity log for " + id + ": " + error.message.split("\n")[0]);
    return 0;
  }
}

// `complete` is false when a device stopped before it ran its whole selection, so failures may be missing here.
function reportHealth({ commit, shard }, reports, complete) {
  const { budgetSeconds } = durations;
  const findings = testHistories(reports).flatMap(row => {
    const failed = row.attempts.some(a => a.result === "Failed");
    const flaky = failed && row.attempts.at(-1).result === "Passed";
    for (const a of row.attempts) {
      if (a.seconds > budgetSeconds && a.bundle && row.id.startsWith(ui + "/")) a.launch = launchTime(a.bundle, row.id);
    }
    const slow = row.attempts.some(a => a.seconds - (a.launch ?? 0) > budgetSeconds && a.result !== "Skipped");
    return failed || slow ? [{ ...row, flaky, slow }] : [];
  });
  writeFileSync(".build/test-health.json", JSON.stringify({ commit, shard, complete, budgetSeconds, findings }, null, 2));
  if (!process.env.GITHUB_STEP_SUMMARY) return;
  const lines = ["### Simulator health", "",
    "Tests over " + budgetSeconds + "s without XCTest's app launches, or with failures, in attempt order.", ""];
  if (!complete) lines.push("**A device stopped before it ran all its tests. Failures may be missing here.**", "");
  if (!findings.length) lines.push("No slow or failed cases recorded.");
  for (const row of findings) {
    const label = [row.id, row.modelName, row.osVersion].join(" ").replace(/[^a-zA-Z0-9_./():, -]/g, "_");
    const outcomes = row.attempts.map(a => a.result + (a.seconds == null ? "" : " " + a.seconds.toFixed(1) + "s")
      + (a.launch ? " with " + a.launch.toFixed(1) + "s XCTest launch" : "") + (a.stage ? " in " + a.stage : ""));
    lines.push("- `" + label + "` " + outcomes.join(" → ") + (row.flaky ? " **Recovered on retry**" : ""));
  }
  appendFileSync(process.env.GITHUB_STEP_SUMMARY, lines.join("\n") + "\n");
}

function run(command, args, env = process.env) {
  const child = spawnSync(command, args, { stdio: "inherit", env });
  if (child.error) throw child.error;
  if (child.status !== 0) throw new Error(command + " exited with " + (child.signal || child.status));
}

// A local run can build both SwiftPM and Xcode products, or just one of them.
let builtDependencies = false;
function buildDependencies() {
  if (builtDependencies) return;
  run("scripts/third-party.sh", ["--build"]);
  builtDependencies = true;
}

function fast(swift = true) {
  buildDependencies();
  run("node", ["scripts/check-responsiveness.mjs"]);
  if (swift) run("xcrun", ["swift", "test", "--jobs", "3"]);
}

function checkout() {
  const git = gitIn(process.cwd());
  return { commit: git(["rev-parse", "HEAD"]).trim(), dirty: !!git(["status", "--porcelain"]) };
}

export async function runDestinations(pad, handset, parallel = false) {
  if (!parallel) {
    await pad();
    return handset();
  }
  // Keep the shared binaries alive until both runners have closed, even if one fails.
  const results = await Promise.allSettled([pad, handset].map(async start => start()));
  const failures = results.filter(r => r.status === "rejected").map(r => r.reason);
  if (failures.length) throw new AggregateError(failures, "Simulator validation failed");
}

const udid = /^id=[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;

async function full(pad, handset, parallel) {
  if (parallel) {
    if (!udid.test(pad) || !udid.test(handset) || pad.toLowerCase() === handset.toLowerCase()) {
      throw new Error("Parallel runs need separate simulator UDIDs in XENON_IPAD and XENON_IPHONE");
    }
  }
  const source = checkout();
  fast();
  const build = buildLocalTests(source);
  await runDestinations(() => simulate(all, pad, build), () => simulate(phone, handset, build), parallel);
}

// Compile without reserving a device. Once this process exits, the pool can
// build another checkout while Simlock leases a simulator for XCTest.
function buildLocalTests(source = checkout()) {
  buildDependencies();
  const derivedData = resolve("DerivedData");
  run("xcodebuild", ["build-for-testing", "-project", "Xenon.xcodeproj", "-scheme", "Xenon",
    "-derivedDataPath", derivedData, "-destination", "generic/platform=iOS Simulator",
    "-jobs", "3", "ARCHS=arm64", "CODE_SIGNING_ALLOWED=NO"]);
  const current = checkout();
  if (current.commit !== source.commit || current.dirty !== source.dirty) {
    throw new Error("Checkout changed during the build. Cannot attribute these binaries.");
  }
  return builtTests(derivedData, source);
}

function builtTests(derivedData, source) {
  const products = join(derivedData, "Build/Products");
  const runs = readdirSync(products).filter(file => file.endsWith(".xctestrun"));
  if (runs.length !== 1) throw new Error("Expected exactly one test run specification in " + products);
  return { ...source, xctestrun: join(products, runs[0]) };
}

function simulatorArgs(build, device, selection) {
  return ["test-without-building", "-xctestrun", build.xctestrun, "-destination", "platform=iOS Simulator," + device,
    "-parallel-testing-enabled", "NO", ...selection.map(id => "-only-testing:" + id)];
}

function localRecoveryEnv() {
  return { ...process.env, TEST_POOL_HOST: "local", TEST_POOL_REQUIRE_SIMLOCK: "1" };
}

// A method result alone cannot prove that a class or target is exhausted.
// Ask the original build for the enabled methods only when that ambiguity arises.
function remainingSelectors(path, build, destination, selection, completed) {
  const pending = selection.filter(id => !completed.has(id));
  const suites = pending.filter(id => [...completed].some(done => done.startsWith(id + "/")));
  if (!suites.length) return pending;
  const output = path + ".inventory.json";
  run("xcodebuild", [...simulatorArgs(build, destination, suites), "-enumerate-tests",
    "-test-enumeration-style", "flat", "-test-enumeration-format", "json",
    "-test-enumeration-output-path", resolve(output)], localRecoveryEnv());
  const { errors, values } = JSON.parse(readFileSync(output, "utf8"));
  if (errors?.length || !values?.length) throw new Error("Cannot enumerate tests. Check " + output);
  const enabled = values.flatMap(value => value.enabledTests.map(test => test.identifier));
  return pending.filter(id => {
    if (!suites.includes(id)) return true;
    const methods = enabled.filter(name => name.startsWith(id + "/"));
    if (!methods.length) throw new Error("No enabled tests found for " + id);
    // Flat Xcode enumeration includes () on XCTest selectors. Swift Testing
    // signatures may already include them in the original result bundle.
    return methods.some(name => !completed.has(name) && !completed.has(name.replace(/\(\)$/, "")));
  });
}

// Only the local queue emits this receipt. A retired lease ID resolves to
// another simulator of the same model and runtime, using the same products.
async function recoverIdleStall(path, selection, build, recovery) {
  // Existing queues omit the source for SpringBoard timeouts.
  const { test, device, source = "springboard" } = JSON.parse(readFileSync(path + ".springboard.json", "utf8"));
  const destination = "id=" + device;
  if (!["springboard", "application"].includes(source) || typeof test !== "string"
      || !/^XenonUITests\/\w+\/test\w+$/.test(test) || !udid.test(destination)
      || !selection.some(id => test === id || test.startsWith(id + "/"))) {
    throw new Error("Unexpected idle stall receipt for " + path);
  }
  const processName = source === "application" ? "Xenon" : "SpringBoard";
  if (recovery?.retry || recovery?.skip.includes(test)) {
    throw new Error(processName + " stalled again during " + test + ". Check " + path);
  }
  console.warn(processName, "stalled twice during", test, "in", path, "Retrying only that method on a fresh lease.");
  const retry = await simulate([test], destination, build, 0, undefined, { device, retry: true, skip: [] });
  if (selection.length === 1 && selection[0] === test) return retry;

  // An interrupted class is not a class pass. Keep the raw bundles separate
  // and never cache a partial result as evidence for the whole selection.
  const partial = readBundle(path);
  describe(partial);
  const siblings = partial.tests.filter(t => t.id !== test);
  if (siblings.some(t => t.result === "Failed")) throw new Error("Other tests failed. Check " + path);
  const completed = new Set([test, ...recovery?.skip ?? []]);
  for (const sibling of siblings) {
    if (["Passed", "Expected Failure"].includes(sibling.result)) completed.add(sibling.id);
  }
  const pending = remainingSelectors(path, build, destination, selection, completed);
  if (!pending.length) return retry;
  const skip = [...completed].filter(id => pending.some(parent => id.startsWith(parent + "/")));
  console.warn("Continuing unrun tests on a fresh lease", pending, "excluding", skip);
  return simulate(pending, destination, build, 0, undefined, { device, skip });
}

// A stock first boot starts about 280 simulator processes, and on a 3-core hosted Mac their threads keep every core
// busy for the whole shard, so WebKit waits seconds for a CPU and misses the 5 s commit stage (XEN-320). Turn off the
// services the tests don't use (scripts/simslim.json) while the simulator is still shut down, boot it, then load
// loopback pages in Safari until one commits within a second or five in a row within 2.5 s. GetMac settles at 1.4 to 2 s
// and never reached the first rule, so it spent the whole 3 minutes on every simulator (XEN-502). A failed
// warm-up leaves xcodebuild to boot.
async function warmSimulator(destination) {
  const started = Date.now();
  const server = createServer((request, response) => {
    server.emit(request.url);
    response.setHeader("Content-Type", "text/html");
    response.end("<!doctype html><title>Warm-up</title><script>fetch('/committed' + location.search)</script>");
  });
  let id = destination.match(/^id=(.+)$/)?.[1];
  try {
    const name = destination.match(/^name=([^,]+),OS=latest$/)?.[1];
    if (!id && name) {
      const { devices } = JSON.parse(execFileSync("xcrun", ["simctl", "list", "devices", "available", "-j"], { encoding: "utf8" }));
      const runtime = Object.keys(devices).filter(key => /\.iOS-[\d-]+$/.test(key))
        .sort((a, b) => b.localeCompare(a, "en", { numeric: true }))
        .find(key => devices[key].some(device => device.name === name));
      id = runtime && devices[runtime].find(device => device.name === name).udid;
    }
    if (!id) throw new Error("no simulator matches " + destination);
    // simslim leaves the simulator booted slim; its stderr names the cause if it cannot.
    execFileSync(install("simslim"), ["on", id, "--profile", "scripts/simslim.json"], { timeout: 600_000 });
    execFileSync("xcrun", ["simctl", "bootstatus", id, "-b"], { stdio: "ignore", timeout: 600_000 });
    const booted = Date.now();
    server.listen(0, "127.0.0.1");
    await once(server, "listening");
    const pages = [];
    for (let page = 1; Date.now() - booted < 180_000; page++) {
      const opened = Date.now();
      // The synchronous launch blocks the event loop, so the page cannot report before the wait starts.
      try {
        execFileSync("xcrun", ["simctl", "openurl", id, `http://127.0.0.1:${server.address().port}/?page=${page}`]);
        await once(server, "/committed?page=" + page, { signal: AbortSignal.timeout(60_000) });
      } catch (error) {
        // Beside a build, the first page can time out on a simulator that is otherwise fine.
        if (page > 1) throw error;
        continue;
      }
      pages.push((Date.now() - opened) / 1000);
      if (pages.at(-1) < 1 || (pages.length >= 5 && pages.slice(-5).every(seconds => seconds < 2.5))) break;
    }
    console.log("Warmed", destination, id, "booted in", (booted - started) / 1000 + "s, pages in", pages.join("s, ") + "s");
    return id;
  } catch (error) {
    console.warn("::warning::Simulator warm-up for " + destination + " failed: " + error.message);
  } finally {
    // An abandoned page would keep Safari's WebKit busy through the tests.
    if (id) spawnSync("xcrun", ["simctl", "terminate", id, "com.apple.mobilesafari"], { stdio: "ignore" });
    server.close();
    server.closeAllConnections();
  }
}

async function simulate(selection, device, build = buildLocalTests(), retries = 0, reports, recovery, retried = false) {
  const root = ".build/xenon-results";
  mkdirSync(root, { recursive: true });
  const dir = mkdtempSync(join(root, "run-"));
  const path = join(dir, "tests.xcresult");
  const args = simulatorArgs(build, device, selection);
  const action = args[0];
  const metadata = { ...build, checkout: checkout(), selection, device, action, recovery };
  writeFileSync(join(dir, "run.json"), JSON.stringify(metadata, null, 2));
  console.log("Results", path, metadata);
  args.push("-resultBundlePath", path);
  if (recovery) args.push(...recovery.skip.map(id => "-skip-testing:" + id));
  const env = recovery ? localRecoveryEnv() : { ...process.env };
  if (!build.shard && selection.some(id => id === ui || id.startsWith(ui + "/"))) {
    env.TEST_POOL_WATCH_SPRINGBOARD = "1";
    env.TEST_POOL_WATCH_APP = bundleId;
  } else {
    delete env.TEST_POOL_WATCH_SPRINGBOARD;
    delete env.TEST_POOL_WATCH_APP;
  }
  const [status, signal] = await once(spawn("xcodebuild", args, { stdio: "inherit", env }), "close");
  if (!build.shard && status !== 0 && existsSync(path + ".springboard.json")) {
    return recoverIdleStall(path, selection, build, recovery);
  }
  if (!existsSync(path)) throw new Error(`No result bundle for ${device} (xcodebuild ${signal ?? status})`);
  // The relaunch and all focused retries pin the simulator by ID.
  const report = readBundle(path, build.shard && status === 65 && !device.startsWith("id="));
  writeFileSync(join(dir, "results.json"), JSON.stringify(report, null, 2));
  const id = report.devices.length === 1 && report.devices[0].deviceId;
  if (recovery && (!id || id.toUpperCase() === recovery.device.toUpperCase())) {
    throw new Error("Idle recovery requires a fresh simulator. Check " + path);
  }
  if (recovery?.retry && report.tests.some(t => t.id !== selection[0])) {
    throw new Error("Unexpected test in focused idle retry. Check " + path);
  }
  if (build.shard && (!id || (device.startsWith("id=") && device !== "id=" + id))) {
    throw new Error("Unexpected regression simulator for " + path);
  }
  if (report.stalled) {
    console.warn("::warning::XCTest failed before running any tests. Relaunching once on " + id);
    return simulate(selection, "id=" + id, build, retries, reports, undefined, retried);
  }
  describe(report);
  verify(report.tests, selection, retried);
  const failed = report.tests.some(t => t.result === "Failed");
  // A failed test can have passing siblings. Infrastructure errors cannot
  // supply reusable evidence, even if Xcode wrote a partial bundle.
  if (build.shard || status === 0 || (failed && status === 65)) reports?.push({ ...report, path });
  if (failed && retries && id && (status === 65 || status === 0)) {
    const subset = failedSelection(report.tests);
    console.warn("::warning::Retrying only failed tests on " + id + ": " + subset.join(", "));
    return simulate(subset, "id=" + id, build, retries - 1, reports, undefined, true);
  }
  if (status !== 0 || failed) throw new Error("Check " + path);
  return path;
}

const receipt = ".build/xenon-validation.json";
const warmedDevices = ".build/warmed-simulators.json";
const digest = value => createHash("sha256").update(value).digest("hex");

// Only isolate ordinary XCTest methods. Helpers, fixture code, app sources,
// tooling, file modes and unrecognized inputs are shared by every method.
function validationKeys(source, selection, pad, handset) {
  if (source.dirty || process.env.TEST_POOL_HOST === "remote") return;
  const version = execFileSync("xcodebuild", ["-version"], { encoding: "utf8" });
  const runtime = selection.pad.length || selection.handset.length
    ? execFileSync("xcrun", ["simctl", "list", "runtimes", "-j"], { encoding: "utf8" }) : undefined;
  const context = JSON.stringify({ pad, handset, version, runtime, sdk: process.env.SDKROOT,
    toolchains: process.env.TOOLCHAINS, developer: process.env.DEVELOPER_DIR, host: process.env.TEST_POOL_HOST });
  const tree = gitIn(process.cwd())(["ls-tree", "-r", "-z", source.commit]);
  const full = createHash("sha256").update(context);
  const common = full.copy();
  const methods = new Map();
  const referenced = new Set();
  for (const entry of tree.split("\0")) {
    const path = entry.slice(entry.indexOf("\t") + 1);
    if (!path || /^(?:(?:README|AGENTS|ENGINE|NOTICE)\.md$|Docs\/|changelog\.d\/|site\/)/.test(path)) continue;
    full.update(entry + "\0");
    const suite = testSuite(path);
    if (!suite || !entry.startsWith("100644 blob ")) {
      common.update(entry + "\0");
      continue;
    }
    const text = readFileSync(path, "utf8");
    // A test called as a helper can affect a different method's proof.
    for (const match of text.matchAll(/(?<!func )\btest\w+\b/g)) referenced.add(match[0]);
    const { methods: members, fixture } = testMembers(text);
    common.update(path + "\0" + fixture + "\0");
    for (const [name, body] of members) {
      if (name.startsWith("test")) methods.set(testOwner(suite) + "/" + name, digest(body));
      else common.update(body + "\0");
    }
  }
  for (const [id, hash] of methods) {
    if (referenced.has(id.split("/").at(-1))) common.update(id + "\0" + hash);
  }
  // A whole suite or an unrecognized method needs the exact source tree.
  const base = common.digest("hex");
  const key = full.digest("hex");
  return { key, method: id => methods.has(id) ? base + methods.get(id) : key };
}

// The map only guides later selections, so a gap in it warns and never changes the regression's result.
function recordCoverage(profiles, products, reports) {
  try {
    const app = join(products, "Build/Products/Debug-iphonesimulator/Xenon.app");
    const tests = testCoverage(profiles, app);
    const results = reports.flatMap(report => report.tests).filter(test => test.id.startsWith(ui + "/"));
    const ran = new Set(results.filter(test => test.result !== "Skipped").map(test => test.id));
    // A test that never passed may have stopped before the code it checks.
    for (const { id } of results) if (!results.some(test => test.id === id && test.result === "Passed")) delete tests[id];
    const missing = [...ran].filter(id => !tests[id]);
    if (missing.length) console.warn("::warning::No recorded app code for " + missing.join(", "));
    const [{ modelName, osVersion }] = reports[0].devices;
    return [{ modelName, osVersion, tests }];
  } catch (error) {
    console.warn("::warning::UI test coverage was not recorded: " + error.message.split("\n")[0]);
    return [];
  } finally {
    rmSync(profiles, { recursive: true, force: true });
  }
}

async function validate(selection, pad, handset) {
  const source = checkout();
  const keys = validationKeys(source, selection, pad, handset);
  const previous = keys && existsSync(receipt) ? JSON.parse(readFileSync(receipt, "utf8")) : {};
  rmSync(receipt, { force: true });
  const passes = {};
  const pending = [];
  for (const [ids, device] of [[selection.pad, pad], [selection.handset, handset]]) {
    const remaining = ids.filter(id => {
      const name = device + "/" + id;
      const saved = previous.passes?.[name];
      if (!saved || saved.key !== keys.method(id) || !existsSync(saved.bundle)) return true;
      console.log("Reusing", id, "on", device, "from", saved.commit, saved.bundle);
      passes[name] = saved;
      return false;
    });
    if (remaining.length) pending.push([remaining, device]);
  }
  const reused = keys && previous.key === keys.key && (!selection.swift || previous.swift);
  if (reused) console.log("Reusing verified validation from", previous.commit, "for", source.commit, "(non-simulator checks)");
  else fast(!!selection.swift);
  const build = pending.length ? buildLocalTests(source) : undefined;
  for (const [ids, device] of pending) {
    const reports = [];
    try {
      await simulate(ids, device, build, 0, reports);
    } finally {
      if (keys && reports.length) {
        const [report] = reports;
        for (const id of ids) {
          const matches = selectedCases(report.tests, id);
          if (matches.length && matches.every(test => test.result === "Passed")) {
            passes[device + "/" + id] = { key: keys.method(id), commit: source.commit, bundle: report.path };
          }
        }
        save();
      }
    }
  }
  if (!pending.length) save();

  function save() {
    if (!keys || JSON.stringify(checkout()) !== JSON.stringify(source)) return;
    mkdirSync(".build", { recursive: true });
    writeFileSync(receipt, JSON.stringify({ key: keys.key, commit: reused ? previous.commit : source.commit,
      swift: selection.swift, passes }));
  }
}

async function main([mode, ...args]) {
  if (mode === "changed-inputs") {
    const [base] = args;
    // Run every check if the PR base is unavailable in the shallow checkout.
    let paths;
    try {
      if (base) paths = changedPaths(gitIn(process.cwd()), base, "HEAD");
    } catch {}
    console.log("package=" + (!paths || paths.some(packageInput)));
    return console.log("bundle=" + (!paths || paths.some(bundleInput)));
  }
  if (mode === "health") {
    if (!args.length) throw new Error("Specify one or more .xcresult paths");
    const reports = [...new Set(args.map(path => resolve(path)))].map(path => readBundle(path));
    if (reports.length === 1) return describe(reports[0]);
    return console.table(recurring(reports));
  }
  if (mode === "failed") {
    if (args.length !== 1) throw new Error("Specify one .xcresult path");
    const report = readBundle(args[0]);
    if (report.devices.length !== 1) throw new Error("Expected one simulator for a focused rerun");
    const id = report.devices[0].deviceId;
    if (!id) throw new Error("Result bundle lacks a device ID");
    return simulate(failedSelection(report.tests), "id=" + id);
  }
  const pad = process.env.XENON_IPAD ? "id=" + process.env.XENON_IPAD : "name=iPad Pro 11-inch (M5),OS=latest";
  const handset = process.env.XENON_IPHONE ? "id=" + process.env.XENON_IPHONE : "name=iPhone 18 Pro,OS=latest";
  const affected = base => withFailed(changedPlan(base), JSON.parse(process.env.FAILED_TESTS || "[]"));
  const assigned = shard => [[shard.pad, pad], [shard.handset, handset]].filter(([selection]) => selection.length);
  // CI starts this before the build. It holds the test lock, so ci-affected waits for it (XEN-508).
  if (mode === "ci-warm") {
    if (args.length !== 1 || !args[0]) throw new Error("Expected a base commit");
    const warmed = {};
    for (const [, device] of assigned(affected(args[0]))) warmed[device] = await warmSimulator(device) ?? null;
    mkdirSync(".build", { recursive: true });
    return writeFileSync(warmedDevices, JSON.stringify(warmed));
  }
  if (mode === "ci-shard" || mode === "ci-affected") {
    const products = args.pop();
    const [index, total] = args.map(Number);
    if (mode === "ci-affected" ? args.length !== 1 || !args[0]
      : args.length !== 2 || !Number.isInteger(index) || index < 1 || index > total) {
      throw new Error("Expected a base commit, or shard index and total shards, then DerivedData");
    }
    const shard = mode === "ci-affected" ? affected(args[0])
      : regressionShards(uiSources(), total)[index - 1];
    const build = builtTests(resolve(products), { ...checkout(), shard: mode === "ci-affected" ? "affected" : index });
    // A package-only change selects no simulator tests, and in the whole-bundle fallback only one Mac runs UI
    // tests. Preserve an empty assignment explicitly for the artifact check.
    if (!shard.pad.length && !shard.handset.length) {
      mkdirSync(".build/xenon-results", { recursive: true });
      writeFileSync(".build/xenon-results/assignment.json", JSON.stringify({ ...build, ...shard }));
      return;
    }
    const errors = [], reports = [], coverage = [];
    let complete = true;
    const profiles = process.env.RECORD_COVERAGE === "true" ? resolve(".build/ui-profiles") : undefined;
    // xcodebuild passes it to the UI tests as XENON_COVERAGE.
    if (profiles) process.env.TEST_RUNNER_XENON_COVERAGE = profiles;
    const ready = existsSync(warmedDevices) ? JSON.parse(readFileSync(warmedDevices, "utf8")) : {};
    for (const [selection, device] of assigned(shard)) {
      const warmed = device in ready ? ready[device] : await warmSimulator(device), first = reports.length;
      if (profiles) mkdirSync(profiles, { recursive: true });
      try {
        await simulate(selection, device, build, 2, reports);
      } catch (error) {
        errors.push(error);
      }
      // simulate() keeps a bundle only once every requested test has run in it.
      if (reports.length === first) complete = false;
      if (profiles) coverage.push(...recordCoverage(profiles, products, reports.slice(first)));
      const ran = reports[first]?.devices[0]?.deviceId;
      if (warmed && ran && ran.toUpperCase() !== warmed.toUpperCase()) {
        console.warn("::warning::Warmed simulator " + warmed + " but " + device + " ran on " + ran);
      }
    }
    reportHealth(build, reports, complete);
    if (coverage.length) {
      writeFileSync(".build/ui-coverage.json", JSON.stringify({ commit: build.commit, shard: Number.isInteger(index) ? index : null, devices: coverage }));
    }
    if (errors.length) throw new AggregateError(errors, "Simulator regression failed");
    return;
  }
  if (mode === "focus" || (mode === "phone" && args.length)) {
    if (!args.length || args.some(id => !/^Xenon(?:UI)?Tests\/\w+(?:\/[^/]+)?$/.test(id))) {
      throw new Error("Specify XenonTests/Suite[/method] or XenonUITests/Suite[/method]");
    }
    return simulate(args, mode === "phone" ? handset : pad);
  }
  if (mode === "affected") {
    if (args.length && args.join(" ") !== "--dry-run") throw new Error("Expected --dry-run or no options");
    const selection = changedPlan();
    console.log("Validation", selection);
    if (args.length) return;
    for (const check of selection.checks ?? []) run("node", [check]);
    if (selection.native) return validate(selection, pad, handset);
    return;
  }
  if (mode === "full" && args.length === 1 && args[0] === "--parallel") return full(pad, handset, true);
  if (args.length) throw new Error("Unexpected arguments for " + mode);
  switch (mode) {
    case "fast": return fast();
    case "prepush": return fast(false);
    case "phone": return simulate(phone, handset);
    case "integration": return simulate([hosted], pad);
    case "ui": return simulate([ui], pad);
    case "full": return full(pad, handset);
    default: throw new Error("Unknown test mode " + mode);
  }
}

if (import.meta.main) {
  const args = process.argv.slice(2);
  // A kernel lock survives neither a crash nor a killed process. Waiting here holds no lease.
  if (process.platform === "darwin" && !args.includes("--dry-run") && !["health", "fast", "prepush", "changed-inputs"].includes(args[0]) &&
      process.env.XENON_TEST_LOCK !== process.cwd()) {
    mkdirSync(".build", { recursive: true });
    const child = spawnSync("/usr/bin/lockf", ["-k", ".build/xenon-test.lock", process.execPath, process.argv[1], ...args], {
      stdio: "inherit", env: { ...process.env, XENON_TEST_LOCK: process.cwd() },
    });
    if (child.error) throw child.error;
    process.exitCode = child.status ?? 1;
  } else {
    try {
      await main(args);
    } catch (error) {
      // A failed explicit rerun supersedes earlier successful local evidence.
      if (["focus", "phone", "failed", "integration", "ui", "full"].includes(args[0])) rmSync(receipt, { force: true });
      throw error;
    }
  }
}
