#!/usr/bin/env bash
# Shared simulator preparation; native and UI suites run on separate CI hosts.
set -euo pipefail
SCANNER_TEST_TARGET="${1:?Expected an allowlisted native or UI suite}"
SCANNER_REVIEW_SIZE=""
SCANNER_REVIEW_SCOPE=full
SCANNER_REVIEW_APPEARANCES=(light dark)
SCANNER_REVIEW_LOCAL=""
SCANNER_LOG=NativeTests.log
case "$SCANNER_TEST_TARGET" in
  review-compact|review-standard|review-large)
    SCANNER_REVIEW_SIZE=${SCANNER_TEST_TARGET#review-}
    unset TEST_RUNNER_POKEDEN_REVIEW_SKIP_AUDITS
    if [ "$#" -eq 6 ] && [ "$2" = --local ]; then
      # The Mac launcher owns a fresh output folder and holds the build-cache lock.
      SCANNER_REVIEW_SCOPE=$3
      case "$4" in
        light|dark) SCANNER_REVIEW_APPEARANCES=("$4") ;;
        both) ;;
        *) echo "Invalid appearance" >&2; exit 2 ;;
      esac
      case "$5" in
        audit) ;;
        skip) export TEST_RUNNER_POKEDEN_REVIEW_SKIP_AUDITS=1 ;;
        *) echo "Invalid audit setting" >&2; exit 2 ;;
      esac
      SCANNER_REVIEW_LOCAL=$6
      SCANNER_LOG="$SCANNER_REVIEW_LOCAL/logs/$SCANNER_REVIEW_SIZE.log"
      SCANNER_REVIEW_OUTPUT="$SCANNER_REVIEW_LOCAL/captures"
      [ -d "$SCANNER_REVIEW_OUTPUT" ] && [ -d "$SCANNER_REVIEW_LOCAL/logs" ] && [ ! -e "$SCANNER_LOG" ] || {
        echo "Start a new review with ./review.command" >&2; exit 2;
      }
    elif [ "$#" -eq 1 ]; then
      # A stale capture must never count towards a new review.
      SCANNER_REVIEW_OUTPUT="ReviewCaptures-$SCANNER_REVIEW_SIZE"
      mkdir "$SCANNER_REVIEW_OUTPUT"
    else
      echo "Run the simulator review on its own" >&2; exit 2
    fi
    set -- CardShowScannerUITests/ReviewSellerUITests CardShowScannerUITests/ReviewWorkflowUITests CardShowScannerUITests/ReviewShowUITests CardShowScannerUITests/ReviewExplorerUITests
    SCANNER_TEST_TARGET=$1
    ;;
esac
SCANNER_TEST_SELECTION=(-only-testing:"$SCANNER_TEST_TARGET")
SCANNER_UI_RUN=false
for SCANNER_ALLOWED_TARGET in "$@"; do
  case "$SCANNER_ALLOWED_TARGET" in
    CardShowScannerUITests/ReviewSellerUITests|CardShowScannerUITests/ReviewWorkflowUITests|CardShowScannerUITests/ReviewShowUITests|CardShowScannerUITests/ReviewExplorerUITests) ;;
    CardShowScannerTests/InventoryCheckTests|CardShowScannerTests/InventoryCheckCommitTests|CardShowScannerTests/ShowTransactionsTests|CardShowScannerUITests/InventoryCheckUITests) ;;
    CardShowScannerTests/InventoryProfilesTests|CardShowScannerTests/BetaSetupTests|CardShowScannerTests/BetaFeedbackTests|CardShowScannerTests/TCGTrackingCredentialsTests|CardShowScannerTests/BetaIPAllowlistSyncTests|CardShowScannerUITests/BetaSetupUITests|CardShowScannerUITests/PricingSourceUITests) ;;
    CardShowScannerTests/PSAResearchTests|CardShowScannerTests/NSPCatalogTests|CardShowScannerTests/NSPClientTests|CardShowScannerTests/NSPRecognitionTests|CardShowScannerTests/NSPSettingsTests|CardShowScannerTests/NSPPhotoReviewTests) ;;
    CardShowScannerUITests/PhotoScanUITests/testCloudPreviewRequiresConfirmationAndASeparateSave|CardShowScannerUITests/PhotoScanUITests/testHybridCancellationKeepsTheLocalMatch) ;;
    CardShowScannerTests/ShowPickListTests|CardShowScannerTests/ShowPickListStoreTests|CardShowScannerTests/ShowPickListTransferCSVTests|CardShowScannerUITests/ShowPickListUITests) ;;
    CardShowScannerTests/CardShowInventoryServiceTests|CardShowScannerTests/CardShowInventoryModelTests|CardShowScannerTests/CardShowInventoryRoutingTests|CardShowScannerTests/ShowWebsiteLocationsTests|CardShowScannerTests/LeftoverStockStoreTests|CardShowScannerTests/LeftoverStockModelTests) ;;
    CardShowScannerTests/NiimbotProtocolTests|CardShowScannerTests/ScannerDiagnosticsTests|CardShowScannerTests/NiimbotImageTransferPreferencesTests) ;;
    CardShowScannerTests/NiimbotRollReadCoordinatorTests|CardShowScannerTests/NiimbotLabelCatalogTests|CardShowScannerTests/NiimbotLabelProductResolverTests) ;;
    CardShowScannerTests/LabelPrintQueueTests|CardShowScannerTests/LabelPrintRunOutcomeTests|CardShowScannerTests/CustomPriceTagTests) ;;
    CardShowScannerTests/PriceTagDesignTests|CardShowScannerTests/PriceTagArtworkTests) ;;
    CardShowScannerTests/InventoryLabelTests|CardShowScannerTests/AdaptiveLabelRenderingTests|CardShowScannerTests/CustomLabelQueueTests) ;;
    CardShowScannerTests/ShowInventorySortTests|CardShowScannerTests/InventoryLabelBatchTests|CardShowScannerTests/MissingListPricesTests|CardShowScannerTests/TagPricingContextTests) ;;
    CardShowScannerTests/ShowInventoryReconciliationTests/testCombinedAvailableInventoryProjectsEachVisibleLotOnceAndMatchesScopedCostAndSourceTotals|CardShowScannerTests/ShowInventoryReconciliationTests/testCombinedAvailableInventoryFollowsWebsiteAdoptionAndInvalidatesAfterClearAndSale) ;;
    CardShowScannerUITests/InventoryLabelsUITests/testTagPreviewsKeepTheSelectedListAndItsExactCopies|CardShowScannerUITests/InventoryLabelsUITests/testUnaddedSavedListCanPreviewTagsWithoutEnteringInventory|CardShowScannerUITests/InventoryLabelsUITests/testSavedListSelectOnlyResultsProtectsHiddenCards|CardShowScannerUITests/InventoryLabelsUITests/testPrintFromListKeepsTheInventorySourceAndLocationFixed) ;;
    CardShowScannerUITests/InventoryLabelsUITests/testExplicitlySelectedCardQueuesReplacementAfterKeepingExistingStickerAcrossRelaunch) ;;
    CardShowScannerTests/ShowBudgetTests|CardShowScannerTests/ShowBudgetStoreTests|CardShowScannerTests/ShowCostLedgerTests) ;;
    CardShowScannerTests/OwnedListInventoryTests|CardShowScannerTests/ShowInventoryReconciliationTests|CardShowScannerTests/ShowTransactionListServiceTests) ;;
    CardShowScannerTests/ShowInventoryCSVExportTests|CardShowScannerTests/ShowInventorySKUResolverTests) ;;
    CardShowScannerTests/LeftoverStockReconciliationTests|CardShowScannerTests/LeftoverStockModelTests|CardShowScannerTests/CardShowInventoryClientTests|CardShowScannerTests/ShowInventoryBridgeTests) ;;
    CardShowScannerTests/ScannerQuickActionTests|CardShowScannerTests/ScannerUndoTests|CardShowScannerTests/TagApprovalStoreTests) ;;
    CardShowScannerTests/CardShowScannerTests/testWarmScannerUsesPromotedSessionAfterManualFirstCard) ;;
    CardShowScannerTests/CardShowScannerTests/testOpeningAndAbandoningDraftScansNeverPersistsEmptyListsOrSessions) ;;
    CardShowScannerTests/CardShowScannerTests/testEmptyOrFailedReplacementDraftPreservesPreviousSessionOffersAndUnrelatedList) ;;
    CardShowScannerTests/CardShowScannerTests/testBatchReopensWithSameIdentityGameRatesAndSavedCards) ;;
    CardShowScannerTests/LabelPrintProgressSessionTests|CardShowScannerTests/ScannerPageRecoveryTests|CardShowScannerTests/DeviceHealthMonitorTests|CardShowScannerTests/DeviceHealthValuesTests) ;;
    CardShowScannerTests/ScannerTextRecognitionTests|CardShowScannerTests/ScannerTextProviderPreferenceTests|CardShowScannerTests/ScannerTextRecognitionStateTests|CardShowScannerTests/ScannerTextRecognitionFlowTests) ;;
    CardShowScannerTests/ManualCatalogFilterTests|CardShowScannerTests/LocalScannerServerTests) ;;
    CardShowScannerTests/OpportunitiesTests|CardShowScannerTests/MarketActivityPresentationTests|CardShowScannerTests/MarketEvidenceTests|CardShowScannerTests/MarketInsightsTests) ;;
    CardShowScannerTests/CardResearchModelTests|CardShowScannerTests/ResearchEvidenceTests|CardShowScannerTests/ResearchTests) ;;
    CardShowScannerTests/DirectResearchTests|CardShowScannerTests/BetaAPICadenceTests|CardShowScannerTests/ResearchConnectionTests) ;;
    CardShowScannerTests/OpenAPISetResolverTests|CardShowScannerTests/OpenAPIProductLookupTests) ;;
    CardShowScannerTests/CardImageQualityTests|CardShowScannerUITests/CardImageQualityUITests|CardShowScannerTests/CardShowScannerTests/testBridgeKeepsExactCandidateArtworkAndIgnoresUnusableOptionalArtwork) ;;
    CardShowScannerTests/ScannerDownloadPreviewTests|CardShowScannerTests/ScannerDownloadGateTests) ;;
    CardShowScannerTests/ScannerDatabaseCacheTests|CardShowScannerTests/ScannerDatabaseUpdaterTests|CardShowScannerTests/ScannerGameCatalogTests) ;;
    CardShowScannerUITests/ScannerDownloadPreviewUITests) ;;
    CardShowScannerTests/ManualCardSearchTests|CardShowScannerTests/OpenAPIMarketPricingTests|CardShowScannerTests/TCGGameRegistryTests|CardShowScannerTests/TCGGamePricingTests|CardShowScannerTests/CardEditorPricingTests) ;;
    CardShowScannerTests/PhotoScanStateTests|CardShowScannerTests/PhotoScanProviderPreferenceTests|CardShowScannerTests/ScannerManualSearchLifecycleTests) ;;
    CardShowScannerTests/CameraPermissionTests) ;;
    CardShowScannerUITests/PhotoScanUITests/testUnmatchedPhotoOffersRetakeAndRemembersMode|CardShowScannerUITests/PhotoScanUITests/testPhotoPreviewFillsWindowAfterMatchAndManualSearch|CardShowScannerUITests/PhotoScanUITests/testBinderPageReviewsOneCardAtATimeAndReturnsToPhotoPreview) ;;
    CardShowScannerUITests/LeftoverStockFlowTests/testCompletedCountExportsOnlyPositiveAbsoluteStockWithoutChangingInventory|CardShowScannerUITests/LeftoverStockFlowTests/testChoosesWebsiteLocationAndExplicitlyRestartsWithAnotherBaseline) ;;
    CardShowScannerUITests/ReviewPresentationUITests/testManualFiltersAndQuerySurviveConfirmationBack) ;;
    CardShowScannerUITests/ReviewPresentationUITests/testSuccessfulManualAddClosesBothSheetsAndCommitsOneRow|CardShowScannerUITests/ReviewPresentationUITests/testCancellingManualConfirmationKeepsSearchAndDoesNotSave) ;;
    CardShowScannerUITests/InventoryLabelsUITests/testCustomPrintStartsFromPreviewWithoutAQueueStepAndWaitsForFinalAcknowledgement|CardShowScannerUITests/InventoryLabelsUITests/testSelectedInventoryPrintsDirectlyAndCompletedReceiptsDoNotBlockCustomTags|CardShowScannerUITests/InventoryLabelsUITests/testDirectPrintFailureRetainsUncertainLabelsAndRequiresCheckingBeforeRetry) ;;
    CardShowScannerUITests/ReviewPresentationUITests/testMissingPricesRefreshUpdatesUnknownCardAndPreservesKnownZero) ;;
    CardShowScannerUITests/InventoryLabelsUITests/testPriceTagDesignerSavesTemplate) ;;
    CardShowScannerUITests/InventoryLabelsUITests/testStockQuantitiesEnableWholeLotStickerConfirmation) ;;
    CardShowScannerUITests/InventoryLabelsUITests/testSellerTemplateRequiresAnIdentifierAndRestoresIt|CardShowScannerUITests/InventoryLabelsUITests/testSearchingSourceLabelsProtectsHiddenCopies) ;;
    CardShowScannerUITests/InventoryLabelsUITests/testSelectedInventoryIsReadyImmediatelyOnFirstNavigation|CardShowScannerUITests/InventoryLabelsUITests/testReselectedInventoryIsReadyImmediatelyWithoutLayoutChanges|CardShowScannerUITests/InventoryLabelsUITests/testPrintAllIsReadyImmediatelyWithoutLayoutChanges) ;;
    CardShowScannerUITests/InventoryLabelsUITests/testAddAndPrepareOpensOnlyNewCopiesAndReturnsToTheList) ;;
    CardShowScannerUITests/InventoryLabelsUITests/testGradedTagKeepsCardAndGradeInPrintOrderWithoutResearchAccount) ;;
    CardShowScannerUITests/BetaSetupUITests/testAddingLocalLocationMakesItAvailableToTheScannerAfterRelaunch) ;;
    CardShowScannerUITests/BetaSetupUITests/testStandaloneScanDefaultsToUnassignedAndSurvivesRestart) ;;
    CardShowScannerUITests/BetaSetupUITests/testStandaloneScanGoesOnlyToBinderAndSurvivesRestart) ;;
    CardShowScannerUITests/InventoryLabelsUITests/testInventoryPrintOrderSortsNumericPricesAndRemembersSelection) ;;
    CardShowScannerUITests/InventoryLabelsUITests/testQueuedPrintOrderMatchesSortedCopiesAndKeepsAppliedLabelsAcrossRelaunch|CardShowScannerUITests/InventoryLabelsUITests/testSavedListPrintShowsCardAndStickerBeforeReturningToList|CardShowScannerUITests/InventoryLabelsUITests/testPausedInventoryPrintShowsOnlyConfirmedLabelsAndAllowsQueueReview) ;;
    CardShowScannerUITests/InventoryLabelsUITests/testGameFilterCarriesFromInventoryIntoPrintedLabelBatch) ;;
    CardShowScannerUITests/InventoryLabelsUITests/testPaperModeCanBeChosenOfflineWithoutStartingBluetooth|CardShowScannerUITests/InventoryLabelsUITests/testPaperModePreferenceAndUnprintedQueueSurviveRelaunch|CardShowScannerUITests/InventoryLabelsUITests/testPaperModeQueueReplacementPreservesLabelContentAndInventory) ;;
    CardShowScannerUITests/InventoryLabelsUITests/testPauseDuringUploadKeepsEveryUnconfirmedCopyAvailableForReview|CardShowScannerUITests/InventoryLabelsUITests/testPauseKeepsProgressForQueueReviewInsteadOfReturningToPriceTags) ;;
    CardShowScannerUITests/InventoryLabelsUITests/testSingleCardDraftIsIsolatedAndAcceptsZeroWithoutClampingCopies|CardShowScannerUITests/InventoryLabelsUITests/testSingleCardDraftCancelPreservesInventoryAndBudget) ;;
    CardShowScannerUITests/AppNavigationUITests/testEditableCardRetainsMainTabsAndUnsavedDraftThroughResearchAndConnection|CardShowScannerUITests/AppNavigationUITests/testEditableCardSavesOnlyWhenExplicitlySavedAfterSwitchingTabs) ;;
    CardShowScannerUITests/AppNavigationUITests/testSwitchingMainTabsDoesNotCreateListsOrOpenTheCamera) ;;
    CardShowScannerUITests/AppNavigationUITests/testOpenExistingListReturnsToListsRootAfterShowDetailsAndRetainedListNavigation) ;;
    CardShowScannerUITests/ReviewPresentationUITests/testListLookupStaysVisibleAfterScrollingAndPreservesCardsAndOfferDraft|CardShowScannerUITests/ShowTransactionsUITests/testOwnedScannedListEntersInventoryOnceWithoutChangingShowCash|CardShowScannerUITests/InventoryLabelsUITests/testCustomPrintingShowsProgressWaitsForFinalAcknowledgementAndReturnsToPriceTags) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testSourceRescanCanDisableTagChecksAndCancelWithoutChangingStock|CardShowScannerUITests/CardShowInventoryUITests/testReplaceRequiresConfirmationAndCancelDoesNotImport|CardShowScannerUITests/CardShowInventoryUITests/testDirectSourceFixtureCanCancelLocalRescanAndStillMergeWebsiteStock) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testAddNewCardsMenuOpensTheAdditiveScanner|CardShowScannerUITests/ShowTransactionsUITests/testShowInventoryContinuesStagedScanAfterRelaunch) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testReadyForShowOpensInventoryAndPreservesStock) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testWorkingInventoryExportUsesAllGamesAndSeparatesImportModes|CardShowScannerUITests/ShowTransactionsUITests/testMovingOneCopyFromTopLoadersToBinderPersistsWithoutChangingShowStock) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testSourceFromSavedListAndClearAThirdWebsiteInventoryKeepsOtherLocations|CardShowScannerUITests/ShowTransactionsUITests/testAllInventoryShowsCombinedCopiesRoutesActionsAndRemembersChosenLocation|CardShowScannerUITests/ShowTransactionsUITests/testMixedInventorySelectionReviewsExactCopiesForTransactionsTagsAndDeletion|CardShowScannerUITests/ShowTransactionsUITests/testInventorySelectionAndConfirmationCartKeepStockUntilTheSaleIsRecorded) ;;
    CardShowScannerUITests/AppNavigationUITests/testWebsiteLocationsSelectionSurvivesRelaunchAndKeepsDuplicateNamesSeparate|CardShowScannerUITests/AppNavigationUITests/testWebsiteLocationFoldersAndSearchSelectTheSameWebsiteIDsAcrossReentry) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testWebsiteSourceFolderSwitchImportsIntoPairedInventoryAndReturnsToIt|CardShowScannerUITests/ShowTransactionsUITests/testNamedWebsiteExportsKeepSelectedWebsiteIDsAndCountsSeparate|CardShowScannerUITests/ShowTransactionsUITests/testSelectedInventoryWithoutAWebsiteBaselineRequiresSignInForAdditions) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testShowSourceRestoresPrintedPriceAndAppendsCardsToTheSameList|CardShowScannerUITests/ScanConfirmationUITests/testSwipeDeletesOneScannedCopyFromThePreviewAndSavedList) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testFinishingReplacementScanShowsSummaryBeforeReturningToShowInventory|CardShowScannerUITests/ShowTransactionsUITests/testChooseShowAndReviewDatesFromInventoryPreservesGameFilter) ;;
    CardShowScannerUITests/ScanConfirmationUITests/testTopVisualMatchesShowBothVariantsAndConfirmSecond) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testClearAndRescanUsesTheOnlySavedCondition|CardShowScannerUITests/ShowTransactionsUITests/testClearAndRescanRequiresChoiceWhenConditionsDiffer) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testPendingReplacementListReviewsBeforeApplyingAndCanContinueScanning) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testBinderLocationCanScanAPageWithTagChecksEnabled) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testPostShowCountCanAddMoreCardsWithoutReplacingEarlierStock|CardShowScannerUITests/ShowTransactionsUITests/testPostShowMissingChoiceSurvivesReviewAndReplacement) ;;
    CardShowScannerUITests/ScanConfirmationUITests/testPreferredScanConditionSurvivesOneCardOverrideAndSavesBothGrades) ;;
    CardShowScannerUITests/ScanConfirmationUITests/testRecentCardDrawerKeepsActionsOnScreenAtAccessibilityTextSize) ;;
    CardShowScannerUITests/ScanConfirmationUITests/testWhiteFlarePatternSelectionSavesTheChosenProduct) ;;
    CardShowScannerUITests/PhotoScanUITests/testQuickFeedbackPreservesCameraAndMatchReview) ;;
    CardShowScannerUITests/PhotoScanUITests/testQuickFeedbackIsAvailableOnEveryHomeTab) ;;
    CardShowScannerUITests/ScanConfirmationUITests/testMixedScanDestinationsSurviveRelaunchAndAddToTheirInventories|CardShowScannerUITests/ScanConfirmationUITests/testScannerSelectsAndRemembersArbitraryWebsiteDestination) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testGroupedSKUExpandsItsLotsAndKeepsSourceAndLocationQuantitiesSeparate) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testInventorySearchCountsCopiesByLocationAndRetainsHiddenSelections|CardShowScannerUITests/ShowTransactionsUITests/testAccessibilitySizeSelectionMenuClearsTheChosenLotWithoutChangingStock) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testChangingShowAddScanLocationKeepsPreviousDraftAndAddsOnlyToBinder|CardShowScannerUITests/ShowTransactionsUITests/testChangingRescanLocationKeepsPreviousCountAndReplacesOnlyBinder) ;;
    CardShowScannerUITests/ScanConfirmationUITests/testFinishOpensExactListFromNewAndResumedScans|CardShowScannerUITests/ScanConfirmationUITests/testListQuantityEditsKeepDuplicateRowsIndependentAndCancelDraft) ;;
    CardShowScannerTests/ShowInventoryReconciliationTests/testRescanRestoresStagedCopyIdentifiersCardEditsAndTagReadsAfterReopen) ;;
    CardShowScannerUITests/InventoryLabelsUITests/testPriceChangedShowsOnlyMismatchedScannedCopiesAndKeepsPrintedPriceAtBoundary|CardShowScannerUITests/InventoryLabelsUITests/testReopenedFinishedScanPreviewsOnlyItsReplacementLabels) ;;
    CardShowScannerUITests/InventoryLabelsUITests/testUnprintedInventoryQueueSurvivesDismissalAndRelaunch|CardShowScannerUITests/InventoryLabelsUITests/testQueuedPreviewAndBackRetainTheSameDraft|CardShowScannerUITests/InventoryLabelsUITests/testCustomAndBulkDraftsRequireExplicitReplacementAndKeepPreferences|CardShowScannerUITests/InventoryLabelsUITests/testPrintingFailureStaysAvailableForReviewWithoutAutomaticRetryOrNavigation) ;;
    CardShowScannerUITests/InventoryLabelsUITests/testBatchSearchCopiesPreviewAndSavedQueueSurviveRelaunch) ;;
    CardShowScannerTests|CardShowScannerUITests|CardShowScannerUITests/ResearchUITests|CardShowScannerUITests/MarketEvidenceUITests|CardShowScannerUITests/AppNavigationUITests|CardShowScannerUITests/ShowBudgetUITests|CardShowScannerUITests/ShowTransactionsUITests|CardShowScannerUITests/CardShowInventoryUITests|CardShowScannerUITests/ReviewPresentationUITests|CardShowScannerUITests/ListBulkDeletionUITests) ;;
    CardShowScannerTests/TradeTransactionTests) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testPurchasedCostAcquisitionReceiptPersistsAcrossRelaunch) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testPurchasedCostQuickSaleProfitAndReceiptPersistAcrossRelaunch) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testPurchasedCostSaleAndPurchaseUndoRestoreBudgetInventoryAndProfit) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testLegacyCostZeroAndUnknownStayDistinctAndQuickSaleHasNoFee) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testUnknownCostQuickSaleProfitAndUndoPersistAcrossRelaunch) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testMixedLocationCheckoutPreservesCashAndImmediateUndoRestoresBothCopies) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testInventoryCheckoutCanAddAnotherLocationAndUndoInPlace) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testPurchaseMovesOnlyIncomingStockAndImmediateUndoReleasesTheList) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testTradeCashDirectionsMatchAgreedTotalsAndUndoRestoresFunds) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testMultiCardSaleAndUndoPersistInventoryAndBudgetAcrossRelaunch) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testEvenTradeRequiresExplicitConcessionAndKeepsCashAtZero) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testInventorySearchSubmissionDismissesKeyboardAndReturnsToPinnedCheckout) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testInlineSaleCashStartsBlankAndRejectsChangeWithoutOpeningAnotherScreen) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testRepeatedInlineSaleCashReplacesTheAmountAndKeepsItWhenCardsChange) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testEditingIncomingListReturnsToSameDealWithoutRecordingAndKeepsNegotiatedAmount) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testOfferCheckoutUsesTheSelectedListAndExplicitWholeDollarCashWithoutChangingReferences) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testLongOfferCheckoutKeepsCashEntryImmediatelyReachableAndRecordFixedWhileCardsScroll) ;;
    CardShowScannerUITests/ShowTransactionsUITests/testLargeIncomingListKeepsInventoryCheckoutAndReceiptActionsReachable) ;;
    *) echo "Unknown test target" >&2; exit 2 ;;
  esac
  if [[ "$SCANNER_ALLOWED_TARGET" == CardShowScannerUITests* ]]; then SCANNER_UI_RUN=true; fi
done
if [ "$#" -gt 1 ]; then
  shift
  for SCANNER_ADDITIONAL_TARGET in "$@"; do
    SCANNER_TEST_SELECTION+=(-only-testing:"$SCANNER_ADDITIONAL_TARGET")
  done
fi
if [ -n "$SCANNER_REVIEW_LOCAL" ]; then
  scanner_local_selection() {
    local target targets
    targets=$(python3 scripts/ui_review_capture.py targets "$SCANNER_REVIEW_SCOPE" \
      --appearances "${SCANNER_REVIEW_APPEARANCES[@]}" "$@")
    [ -n "$targets" ] || { echo "No review tests selected" >&2; exit 2; }
    SCANNER_TEST_SELECTION=()
    while IFS= read -r target; do
      SCANNER_TEST_SELECTION+=(-only-testing:"$target")
    done <<< "$targets"
    SCANNER_TEST_SELECTION+=(-testLanguage en -testRegion US)
  }
  # Validate the whole retry before creating a simulator. Build once for the
  # union of selected methods, even when light and dark failed different tests.
  scanner_local_selection
else
  # Local retry plans must never narrow an ordinary CI job.
  unset SCANNER_REVIEW_RETRY
fi
# Evidence fixtures run in their own job; the broad UI job retains the existing
# scanner, list, pricing and connection cases without repeating the new charts.
if [ "$SCANNER_TEST_TARGET" = CardShowScannerUITests ]; then
  SCANNER_TEST_SELECTION+=(-skip-testing:CardShowScannerUITests/ReviewSellerUITests)
  SCANNER_TEST_SELECTION+=(-skip-testing:CardShowScannerUITests/ReviewWorkflowUITests)
  SCANNER_TEST_SELECTION+=(-skip-testing:CardShowScannerUITests/ReviewShowUITests)
  SCANNER_TEST_SELECTION+=(-skip-testing:CardShowScannerUITests/ReviewExplorerUITests)
  SCANNER_TEST_SELECTION+=(-skip-testing:CardShowScannerUITests/ResearchUITests)
  SCANNER_TEST_SELECTION+=(-skip-testing:CardShowScannerUITests/MarketEvidenceUITests)
  SCANNER_TEST_SELECTION+=(-skip-testing:CardShowScannerUITests/AppNavigationUITests)
  SCANNER_TEST_SELECTION+=(-skip-testing:CardShowScannerUITests/ShowBudgetUITests)
  SCANNER_TEST_SELECTION+=(-skip-testing:CardShowScannerUITests/ShowTransactionsUITests)
  SCANNER_TEST_SELECTION+=(-skip-testing:CardShowScannerUITests/CardShowInventoryUITests)
  SCANNER_TEST_SELECTION+=(-skip-testing:CardShowScannerUITests/ReviewPresentationUITests)
  SCANNER_TEST_SELECTION+=(-skip-testing:CardShowScannerUITests/ListBulkDeletionUITests)
fi
# Validate all overrides before creating resources or invoking Apple tools.
SCANNER_BUILD_TIMEOUT_SECONDS="${SCANNER_BUILD_TIMEOUT_SECONDS:-1800}"
SCANNER_TEST_TIMEOUT_SECONDS="${SCANNER_TEST_TIMEOUT_SECONDS:-$([ "$SCANNER_UI_RUN" = true ] && echo 3600 || echo 2700)}"
SCANNER_UI_IDLE_TIMEOUT_SECONDS="${SCANNER_UI_IDLE_TIMEOUT_SECONDS:-600}"
SCANNER_CLEANUP_TIMEOUT_SECONDS="${SCANNER_CLEANUP_TIMEOUT_SECONDS:-30}"
export SCANNER_BUILD_TIMEOUT_SECONDS SCANNER_TEST_TIMEOUT_SECONDS SCANNER_UI_IDLE_TIMEOUT_SECONDS SCANNER_CLEANUP_TIMEOUT_SECONDS
python3 - <<'PYBUDGET'
import os, sys
sys.path.insert(0, "scripts")
from process_budget import seconds
for key in ("SCANNER_BUILD_TIMEOUT_SECONDS", "SCANNER_TEST_TIMEOUT_SECONDS", "SCANNER_UI_IDLE_TIMEOUT_SECONDS",
            "SCANNER_CLEANUP_TIMEOUT_SECONDS", "SCANNER_SIMCTL_TIMEOUT_SECONDS"):
    if key in os.environ:
        seconds(os.environ[key])
PYBUDGET
SCANNER_WORK_DIR=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/scanner-tests.XXXXXXXX")
export SCANNER_DEVICE_NAME_FILE="$SCANNER_WORK_DIR/device-name"
DEVICE_ID=""
SCANNER_CHILD=""
SCANNER_REVIEW_REPORTED=false
SCANNER_PHASE="Preparing test runner"
SCANNER_PHASE_STARTED=$SECONDS
scanner_phase() {
  if [ -n "$SCANNER_REVIEW_SIZE" ]; then
    printf '%s finished after %ss.\n' "$SCANNER_PHASE" "$((SECONDS - SCANNER_PHASE_STARTED))"
  fi
  SCANNER_PHASE=$1
  SCANNER_PHASE_STARTED=$SECONDS
  printf '%s\n' "$SCANNER_PHASE"
}
scanner_report_failure() {
  local elapsed=$((SECONDS - SCANNER_PHASE_STARTED))
  local failure="${SCANNER_PHASE} failed after ${elapsed}s (exit $1)."
  if [ "$1" -eq 124 ]; then
    failure="${SCANNER_PHASE} timed out after ${elapsed}s (exit 124)."
  fi
  # Publish the original failure even if CoreSimulator stalls during cleanup.
  printf '::error title=Scanner test runner::%s See %s for progress.\n' "$failure" "$SCANNER_LOG" >&2
  printf '\n%s\n' "$failure" >> "$SCANNER_LOG" || true
}
scanner_finish() {
  SCANNER_EXIT_CODE=$?
  trap - EXIT
  trap '' INT TERM HUP
  if [ "$SCANNER_EXIT_CODE" -ne 0 ] && [ "$SCANNER_REVIEW_REPORTED" = false ]; then
    scanner_report_failure "$SCANNER_EXIT_CODE"
  fi
  if [ -n "$SCANNER_CHILD" ]; then
    kill -TERM "$SCANNER_CHILD" 2>/dev/null || true
    wait "$SCANNER_CHILD" 2>/dev/null || true
  fi
  if [ -z "$DEVICE_ID" ] && [ -s "$SCANNER_WORK_DIR/device-id" ]; then
    DEVICE_ID=$(cat "$SCANNER_WORK_DIR/device-id")
  fi
  if [ "$SCANNER_UI_RUN" = true ] && [ -z "$DEVICE_ID" ] && [ -s "$SCANNER_DEVICE_NAME_FILE" ]; then
    DEVICE_ID=$(python3 scripts/prepare_ui_simulator.py recover) || true
  fi
  if [ "$SCANNER_UI_RUN" = true ] && [ -n "$DEVICE_ID" ]; then
    python3 scripts/prepare_ui_simulator.py shutdown "$DEVICE_ID" || true
    python3 scripts/prepare_ui_simulator.py delete "$DEVICE_ID" || true
  fi
  if [ -n "$SCANNER_REVIEW_LOCAL" ] && [ -f "$SCANNER_WORK_DIR/selection.json" ]; then
    cp "$SCANNER_WORK_DIR/selection.json" "$SCANNER_REVIEW_LOCAL/logs/$SCANNER_REVIEW_SIZE.selection.json" || true
  elif [ -n "$SCANNER_REVIEW_SIZE" ] && [ -z "$SCANNER_REVIEW_LOCAL" ]; then
    # CI uploads this phone's captures before the Linux gallery job runs.
    # Keep the raw build log out of that artifact and preserve Xcode's exit.
    python3 scripts/review_diagnostics.py "$SCANNER_REVIEW_SIZE" "$SCANNER_REVIEW_OUTPUT" \
      "$SCANNER_WORK_DIR" "$SCANNER_LOG" "$SCANNER_EXIT_CODE" || echo "Review diagnostics unavailable." >&2
  fi
  python3 scripts/process_budget.py --seconds "$SCANNER_CLEANUP_TIMEOUT_SECONDS" -- rm -rf "$SCANNER_WORK_DIR" || true
  exit "$SCANNER_EXIT_CODE"
}
trap scanner_finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
# An asynchronous child plus wait lets Bash handle signals immediately rather
# than deferring its trap until a foreground xcodebuild finally exits.
scanner_command() {
  "$@" &
  SCANNER_CHILD=$!
  local status=0
  wait "$SCANNER_CHILD" || status=$?
  SCANNER_CHILD=""
  return "$status"
}
# Preserve the setup error even when Xcode never writes a build log.
scanner_prepare_review() {
  local status=0
  scanner_command python3 scripts/prepare_ui_simulator.py "$@" 2>"$SCANNER_WORK_DIR/setup.log" || status=$?
  cat "$SCANNER_WORK_DIR/setup.log" >&2
  if [ "$status" -ne 0 ]; then cat "$SCANNER_WORK_DIR/setup.log" >> "$SCANNER_LOG" || true; fi
  return "$status"
}
if [ "$SCANNER_UI_RUN" = true ]; then
  scanner_phase "Creating dedicated UI simulator"
  if [ -n "$SCANNER_REVIEW_SIZE" ]; then
    scanner_prepare_review create --review-size "$SCANNER_REVIEW_SIZE" \
      --selection-file "$SCANNER_WORK_DIR/selection.json" > "$SCANNER_WORK_DIR/device-id"
  else
    scanner_command python3 scripts/prepare_ui_simulator.py create > "$SCANNER_WORK_DIR/device-id"
  fi
  DEVICE_ID=$(cat "$SCANNER_WORK_DIR/device-id")
  scanner_phase "Starting dedicated UI simulator"
  if [ -n "$SCANNER_REVIEW_SIZE" ]; then
    scanner_prepare_review boot "$DEVICE_ID"
  else
    scanner_command python3 scripts/prepare_ui_simulator.py boot "$DEVICE_ID"
  fi
  if [ -z "$SCANNER_REVIEW_LOCAL" ]; then
    SCANNER_TEST_SELECTION+=(-testLanguage en -testRegion US)
  fi
else
  scanner_phase "Selecting native simulator"
  scanner_command python3 scripts/process_budget.py --seconds "${SCANNER_SIMCTL_TIMEOUT_SECONDS:-300}" -- xcrun simctl list devices available -j > "$SCANNER_WORK_DIR/devices.json"
  DEVICE_ID=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(next(x["udid"] for k,v in d["devices"].items() if "iOS" in k for x in v if x["name"].startswith("iPhone")))' "$SCANNER_WORK_DIR/devices.json")
fi
# Xcode 16.3/16.4's iOS 18.4/18.5 simulator omits a Swift WebKit symlink.
# Forward Apple's runtime-only workaround to XCTest; keep the app's iOS minimum.
scanner_phase "Checking simulator runtime"
scanner_command python3 -c '
import json, sys, os
sys.path.insert(0, "scripts")
from process_budget import run, seconds
from pathlib import Path
devices = json.loads(run(["xcrun", "simctl", "list", "devices", "available", "-j"], check=True, capture_output=True, timeout=seconds(os.environ.get("SCANNER_SIMCTL_TIMEOUT_SECONDS", 300))).stdout)["devices"]
runtime_id = next(key for key, values in devices.items() if any(device["udid"] == sys.argv[1] for device in values))
runtimes = json.loads(run(["xcrun", "simctl", "list", "runtimes", "-j"], check=True, capture_output=True, timeout=seconds(os.environ.get("SCANNER_SIMCTL_TIMEOUT_SECONDS", 300))).stdout)["runtimes"]
runtime = next(value for value in runtimes if value["identifier"] == runtime_id)
root = Path(runtime["runtimeRoot"]) if runtime.get("runtimeRoot") else Path(runtime["bundlePath"]) / "Contents/Resources/RuntimeRoot"
overlay = root / "System/Cryptexes/OS/usr/lib/swift"
if runtime.get("version", "").startswith(("18.4", "18.5")) and (overlay / "libswiftWebKit.dylib").is_file():
    print(overlay)
' "$DEVICE_ID" > "$SCANNER_WORK_DIR/overlay"
SCANNER_SWIFT_OVERLAY_DIR=$(cat "$SCANNER_WORK_DIR/overlay")
if [ -n "$SCANNER_SWIFT_OVERLAY_DIR" ]; then
  export TEST_RUNNER_DYLD_FALLBACK_LIBRARY_PATH="$SCANNER_SWIFT_OVERLAY_DIR:${TEST_RUNNER_DYLD_FALLBACK_LIBRARY_PATH:-/usr/local/lib:/usr/lib}"
  echo "Using the simulator WebKit Swift-library compatibility path."
fi
# Running Keychain tests needs an application identifier, even on the
# simulator. Ad-hoc signing needs no Apple account or provisioning profile.
# These entitlements/settings exist only for this simulator CI invocation.
# Keep the entitlements path and content stable across incremental Mac builds.
SCANNER_BUILD_ROOT="$SCANNER_WORK_DIR"
if [ -n "$SCANNER_REVIEW_LOCAL" ]; then
  # Swift compiler subprocesses can be denied writes inside Documents even
  # when the launcher can write its own review log. Keep DerivedData and
  # generated entitlements in a stable per-checkout cache outside the source.
  SCANNER_BUILD_ROOT=$(python3 - <<'PY'
from hashlib import sha256
from pathlib import Path
import os
checkout = sha256(os.fsencode(Path.cwd())).hexdigest()[:16]
print(Path.home() / "Library/Caches/PokeDen" / checkout / "SimulatorReview")
PY
  )
  if [ "${SCANNER_REVIEW_EXTRA:-}" = 1 ]; then
    # Parallel builds must not share DerivedData or entitlements.
    SCANNER_BUILD_ROOT="$SCANNER_BUILD_ROOT/$SCANNER_REVIEW_SIZE"
  fi
  mkdir -p "$SCANNER_BUILD_ROOT"
  echo "Xcode build cache: $SCANNER_BUILD_ROOT"
fi
SCANNER_SIMULATOR_ENTITLEMENTS="$SCANNER_BUILD_ROOT/ScannerSimulatorTests.entitlements"
python3 - "$SCANNER_SIMULATOR_ENTITLEMENTS" <<'PY'
import plistlib, sys
from pathlib import Path
path = Path(sys.argv[1])
data = plistlib.dumps({
    'application-identifier': '$(PRODUCT_BUNDLE_IDENTIFIER)',
    'keychain-access-groups': ['$(PRODUCT_BUNDLE_IDENTIFIER)'],
    'get-task-allow': True,
})
if not path.exists() or path.read_bytes() != data:
    path.write_bytes(data)
PY
if [ "$SCANNER_UI_RUN" = true ]; then
  # Compile while the cold simulator starts. Neither a failed build nor failed
  # readiness may proceed to XCTest; both retain the failing command's status.
  # The destination selects one simulator architecture; retain every requested test.
  SCANNER_UI_BUILD_OPTIONS=(-parallel-testing-enabled NO -project CardShowScanner.xcodeproj
    -scheme CardShowScanner -destination "platform=iOS Simulator,id=$DEVICE_ID"
    -derivedDataPath "$SCANNER_BUILD_ROOT/ScannerUITestBuild"
    ONLY_ACTIVE_ARCH=YES
    CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES CODE_SIGN_STYLE=Manual
    CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CODE_SIGN_ENTITLEMENTS="$SCANNER_SIMULATOR_ENTITLEMENTS")
  SCANNER_UI_LOG_OPTIONS=(--log "$SCANNER_LOG")
  if [ -n "$SCANNER_REVIEW_SIZE" ]; then
    # The review needs runnable test binaries, not an editor index.
    SCANNER_UI_BUILD_OPTIONS+=(COMPILER_INDEX_STORE_ENABLE=NO SWIFT_EMIT_LOC_STRINGS=NO)
    if [ -n "$SCANNER_REVIEW_LOCAL" ]; then
      SCANNER_UI_BUILD_OPTIONS+=(POKEDEN_FEEDBACK_HOST=)
      SCANNER_UI_LOG_OPTIONS+=(--progress-seconds 15)
    else
      SCANNER_UI_LOG_OPTIONS+=(--progress-seconds 60)
    fi
    echo "Review on $(uname -m), build limit ${SCANNER_BUILD_TIMEOUT_SECONDS}s, test limit ${SCANNER_TEST_TIMEOUT_SECONDS}s per appearance."
  fi
  scanner_phase "Building UI tests"
  scanner_command python3 scripts/process_budget.py --seconds "$SCANNER_BUILD_TIMEOUT_SECONDS" "${SCANNER_UI_LOG_OPTIONS[@]}" -- xcodebuild build-for-testing "${SCANNER_TEST_SELECTION[@]}" "${SCANNER_UI_BUILD_OPTIONS[@]}"
  scanner_phase "Waiting for UI simulator readiness"
  scanner_command python3 scripts/prepare_ui_simulator.py ready "$DEVICE_ID" >> "$SCANNER_LOG" 2>&1
  if [ -n "$SCANNER_REVIEW_LOCAL" ] && [ "${SCANNER_SKIP_VERBOSE_DIAGNOSTICS:-}" = 1 ]; then
    SCANNER_UI_BUILD_OPTIONS+=(-collect-test-diagnostics never)
  fi
  scanner_test_pass() {
    scanner_command python3 scripts/process_budget.py --seconds "$SCANNER_TEST_TIMEOUT_SECONDS" --idle-seconds "$SCANNER_UI_IDLE_TIMEOUT_SECONDS" "${SCANNER_UI_LOG_OPTIONS[@]}" --append -- xcodebuild test-without-building "${SCANNER_TEST_SELECTION[@]}" "${SCANNER_UI_BUILD_OPTIONS[@]}" -test-timeouts-enabled YES -default-test-execution-time-allowance 360 -maximum-test-execution-time-allowance 360 -resultBundlePath "$1"
  }
  if [ -z "$SCANNER_REVIEW_SIZE" ]; then
    scanner_phase "Running UI tests"
    scanner_test_pass TestResults.xcresult
  else
    # Build once per phone. Preserve successful screens even if a later assertion fails.
    scanner_command python3 scripts/process_budget.py --seconds 30 -- xcrun simctl status_bar "$DEVICE_ID" override \
      --time 09:41 --batteryState charged --batteryLevel 100 || echo "Status bar override unavailable"
    review_status=0
    scanner_review_failure() {
      scanner_report_failure "$1"
      if [ "$review_status" -eq 0 ]; then review_status=$1; fi
    }
    for appearance in "${SCANNER_REVIEW_APPEARANCES[@]}"; do
      scanner_phase "Setting $SCANNER_REVIEW_SIZE appearance to $appearance"
      if scanner_command python3 scripts/process_budget.py --seconds 30 -- xcrun simctl ui "$DEVICE_ID" appearance "$appearance"; then
        scanner_phase "Reviewing $SCANNER_REVIEW_SIZE in $appearance mode"
      else
        scanner_review_failure "$?"
        continue
      fi
      result="$SCANNER_WORK_DIR/$appearance.xcresult"
      exports="$SCANNER_WORK_DIR/$appearance"
      printf '\n--- %s ---\n' "$SCANNER_PHASE" >> "$SCANNER_LOG"
      if [ -n "$SCANNER_REVIEW_LOCAL" ] && [ "${SCANNER_REVIEW_EXTRA:-}" = 1 ]; then
        # Only extra phones need an interruption point between independent routes.
        scanner_command python3 -u scripts/review_steps.py "$SCANNER_WORK_DIR" "$SCANNER_REVIEW_LOCAL" \
          "$SCANNER_REVIEW_SIZE" "$SCANNER_REVIEW_SCOPE" "$DEVICE_ID" "$appearance" \
          "${SCANNER_UI_BUILD_OPTIONS[@]}" || scanner_review_failure "$?"
        scanner_phase "Checking $SCANNER_REVIEW_SIZE $appearance screenshots"
        scanner_command python3 scripts/ui_review_capture.py finish "$SCANNER_WORK_DIR/selection.json" \
          "$appearance" "$SCANNER_REVIEW_OUTPUT" --scope "$SCANNER_REVIEW_SCOPE" || scanner_review_failure "$?"
        continue
      fi
      if [ "${SCANNER_REVIEW_RETRY+x}" = x ]; then
        scanner_local_selection --for-appearance "$appearance"
      fi
      scanner_test_pass "$result" || scanner_review_failure "$?"
      scanner_phase "Exporting $SCANNER_REVIEW_SIZE $appearance attachments"
      if scanner_command python3 scripts/process_budget.py --seconds 180 -- xcrun xcresulttool export attachments \
          --path "$result" --output-path "$exports"; then
        scanner_phase "Checking $SCANNER_REVIEW_SIZE $appearance screenshots"
        scanner_command python3 scripts/ui_review_capture.py export "$exports" "$SCANNER_WORK_DIR/selection.json" \
          "$appearance" "$SCANNER_REVIEW_OUTPUT" --scope "$SCANNER_REVIEW_SCOPE" || scanner_review_failure "$?"
      else
        scanner_review_failure "$?"
      fi
    done
    SCANNER_REVIEW_REPORTED=true
    exit "$review_status"
  fi
else
  scanner_phase "Building and running native tests"
  scanner_command python3 scripts/process_budget.py --seconds "$SCANNER_TEST_TIMEOUT_SECONDS" --log NativeTests.log -- xcodebuild test "${SCANNER_TEST_SELECTION[@]}" -parallel-testing-enabled NO -test-timeouts-enabled YES -default-test-execution-time-allowance 180 -maximum-test-execution-time-allowance 180 -project CardShowScanner.xcodeproj -scheme CardShowScanner -destination "platform=iOS Simulator,id=$DEVICE_ID" ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CODE_SIGN_ENTITLEMENTS="$SCANNER_SIMULATOR_ENTITLEMENTS" -resultBundlePath TestResults.xcresult
fi
