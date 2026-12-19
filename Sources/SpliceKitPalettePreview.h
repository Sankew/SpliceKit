// Included in the palette implementation and in the headless bridge
// fixture. Tab creates a preview. Only Return can start its operation.
- (void)cancelPaletteRun {
    SKDiscardPalettePreview(self.aiResults.firstObject);
    if (self.paletteAgentToken.length) SpliceKit_endAgentActions(self.paletteAgentToken);
    self.paletteAgentToken = nil;
    self.paletteRun = nil;
    self.aiPlanToken = nil;
    self.aiLoading = NO;
}

- (void)triggerAI:(NSString *)query {
    if (self.aiLoading || !self.panel.isVisible || ![query isEqual:self.searchField.stringValue]) return;
    if ([query isEqualToString:self.aiCompletedQuery] && self.aiResults.count > 0) return;
    [self cancelPaletteRun];
    BOOL agent = self.aiEngine == SpliceKitAIEngineAppleAgentic || self.aiEngine == SpliceKitAIEngineGemma4;
    NSDictionary *preview = SKPalettePreview(query, agent, self.aiEngine);
    if (!preview) {
        // Standard inference is read-only. Bind its later action row now.
        [self startPaletteAI:query token:SpliceKit_capturePalettePlan()];
        return;
    }
    self.aiError = preview[@"error"];
    self.aiResults = self.aiError ? nil : @[preview];
    self.aiCompletedQuery = query;
    [self.tableView reloadData];
    [self updateStatusLabel];
    [self updateHeroStageAnimated:YES];
    if (self.aiResults.count) FCPSelectSingleTableRow(self.tableView, 0);
}

- (BOOL)confirmRunPreviewAtRow:(NSInteger)row {
    NSDictionary *preview = self.aiResults.firstObject;
    if (row != 0 || ![preview[@"type"] isEqual:@"run"]) return NO;
    self.aiResults = nil;
    self.aiCompletedQuery = nil;
    NSString *token = SKConfirmPalettePreview(preview, self.searchField.stringValue, self.aiEngine, self.panel.isVisible);
    if (token) {
        [self startPaletteAI:preview[@"name"] token:token];
    } else {
        self.aiError = @"Preview changed or expired. Check the project, selection and playhead, then press Tab again";
        [self.tableView reloadData];
        [self.tableView deselectAll:nil];
        [self updateStatusLabel];
        [self updateHeroStageAnimated:YES];
    }
    return YES;
}
