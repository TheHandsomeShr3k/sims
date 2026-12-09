#ifndef PORT_TO_IOS_CONTENT_GUIDE_H
#define PORT_TO_IOS_CONTENT_GUIDE_H

#import <UIKit/UIKit.h>

static inline NSString *SCPortGuideText(NSString *german, NSString *english) {
    NSString *language = NSLocale.preferredLanguages.firstObject;
    return [language.lowercaseString hasPrefix:@"en"] ? english : german;
}

// A UIKit-only help surface: presenting or dismissing it never starts the game,
// changes content references, imports files or touches saves. The host chooses
// when input should be suspended before calling PortContentGuidePresent.
@interface SCPortContentGuideController : UIViewController
@property(nonatomic) BOOL embeddedBase;
- (instancetype)initWithEmbeddedBase:(BOOL)embeddedBase;
@end

@implementation SCPortContentGuideController

- (instancetype)initWithEmbeddedBase:(BOOL)embeddedBase {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _embeddedBase = embeddedBase;
        self.title = SCPortGuideText(@"Dateien & Inhalte", @"Files & Content");
    }
    return self;
}

- (UILabel *)label:(NSString *)text style:(UIFontTextStyle)style secondary:(BOOL)secondary {
    UILabel *label = [UILabel new];
    label.text = text;
    label.numberOfLines = 0;
    label.font = [UIFont preferredFontForTextStyle:style];
    label.adjustsFontForContentSizeCategory = YES;
    label.textColor = secondary ? UIColor.secondaryLabelColor : UIColor.labelColor;
    if ([style isEqualToString:UIFontTextStyleTitle1] ||
        [style isEqualToString:UIFontTextStyleTitle2] ||
        [style isEqualToString:UIFontTextStyleHeadline]) {
        label.accessibilityTraits |= UIAccessibilityTraitHeader;
    }
    return label;
}

- (UIView *)card:(NSString *)title paragraphs:(NSArray<NSString *> *)paragraphs {
    UIStackView *contents = [UIStackView new];
    contents.axis = UILayoutConstraintAxisVertical;
    contents.spacing = 12;
    [contents addArrangedSubview:[self label:title style:UIFontTextStyleHeadline secondary:NO]];
    for (NSString *paragraph in paragraphs) {
        [contents addArrangedSubview:[self label:paragraph style:UIFontTextStyleBody secondary:NO]];
    }
    contents.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *card = [UIView new];
    card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    card.layer.cornerRadius = 16;
    [card addSubview:contents];
    [NSLayoutConstraint activateConstraints:@[
        [contents.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [contents.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
        [contents.topAnchor constraintEqualToAnchor:card.topAnchor constant:20],
        [contents.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-20]
    ]];
    return card;
}

- (NSString *)filesLocation {
    id name = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    if (![name isKindOfClass:NSString.class] || ![name length]) {
        name = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleName"];
    }
    if (![name isKindOfClass:NSString.class] || ![name length]) name = @"The Sims 4";
    NSString *device = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad ? @"iPad" : @"iPhone";
    return [NSString stringWithFormat:SCPortGuideText(@"Dateien → Durchsuchen → Auf meinem %@ → %@",
                                                     @"Files → Browse → On My %@ → %@"), device, name];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:SCPortGuideText(@"Fertig", @"Done") style:UIBarButtonItemStyleDone target:self action:@selector(closeGuide)];
    self.navigationItem.rightBarButtonItem.accessibilityHint = SCPortGuideText(
        @"Schließt die Anleitung und kehrt zum vorherigen Bildschirm zurück.",
        @"Closes the guide and returns to the previous screen.");

    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    scroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.view addSubview:scroll];

    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 16;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-20],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:24],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-24],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-40]
    ]];

    UILabel *eyebrow = [self label:@"PORTTOIOS · SIMS 4" style:UIFontTextStyleCaption1 secondary:YES];
    [stack addArrangedSubview:eyebrow];
    [stack addArrangedSubview:[self label:SCPortGuideText(@"Deine Dateien.\nDein Spiel.", @"Your files.\nYour game.") style:UIFontTextStyleTitle1 secondary:NO]];
    [stack addArrangedSubview:[self label:
        self.embeddedBase ? SCPortGuideText(
                              @"Die Spieldaten sind in dieser IPA enthalten. Zusätzliche Packs kannst du später über die Dateien-App ergänzen.",
                              @"This IPA includes the game data. You can add more packs later using the Files app.")
                          : SCPortGuideText(
                              @"Dieses Laufzeit-IPA enthält keine Spieldaten. Zum Spielen benötigst du die kompatiblen Daten deiner Sims-4-Mac-Installation und die gewünschten Packs. Importiere sie über die Dateien-App.",
                              @"This runtime IPA contains no game data. To play, you need compatible data from your Sims 4 Mac installation and the packs you want to use. Import them using the Files app.")
        style:UIFontTextStyleBody secondary:YES]];

    [stack addArrangedSubview:[self card:SCPortGuideText(@"Dein Ordner auf diesem Gerät", @"Your folder on this device") paragraphs:@[
        [self filesLocation],
        SCPortGuideText(
            @"Hier liegen die Ordner Data, Delta und The Sims 4 Packs. „Documents“ ist nur der technische Name dieses Bereichs: Lege keinen zusätzlichen Documents- oder Contents-Ordner an.",
            @"The Data, Delta and The Sims 4 Packs folders go here. Documents is just the technical name for this location: do not create an extra Documents or Contents folder.")
    ]]];

    if (self.embeddedBase) {
        [stack addArrangedSubview:[self card:SCPortGuideText(@"Grundspiel ist bereits dabei", @"The base game is already included") paragraphs:@[
            SCPortGuideText(
                @"Du musst Data nicht kopieren. Das Grundspiel und die beim Export ausgewählten Packs sind bereits Teil der IPA.",
                @"You do not need to copy Data. The base game and the packs selected during export are already part of the IPA."),
            SCPortGuideText(
                @"Die sichtbaren Ordner in Dateien sind für spätere Ergänzungen. Eine zusätzliche Data-Kopie ersetzt die eingebauten Spieldaten nicht.",
                @"The folders visible in Files are for later additions. An extra copy of Data does not replace the game data built into the IPA.")
        ]]];
    } else {
        [stack addArrangedSubview:[self card:SCPortGuideText(@"1. Grundspiel auf dem Mac finden", @"1. Find the base game on your Mac") paragraphs:@[
            SCPortGuideText(
                @"Öffne im Finder das Kontextmenü von The Sims 4.app und wähle „Paketinhalt zeigen“. Öffne Contents → Data.",
                @"In Finder, open the context menu for The Sims 4.app and choose Show Package Contents. Open Contents → Data."),
            SCPortGuideText(
                @"Diese Port-Version benötigt die vollständigen Data-Dateien einer Sims-4-Mac-Installation der Spielversion 1.129.39.1230. Beim kleinen Laufzeit-IPA wird beim Export kein Mac-Ordner ausgewählt; die Spieldaten bleiben zum Spielen erforderlich.",
                @"This port requires the complete Data files from a Sims 4 Mac installation running game version 1.129.39.1230. Exporting the small runtime IPA does not require selecting a Mac folder; game data is still needed to play.")
        ]]];
        [stack addArrangedSubview:[self card:SCPortGuideText(@"2. Data auf das Gerät kopieren", @"2. Copy Data to your device") paragraphs:@[
            SCPortGuideText(
                @"Übertrage die Dateien, zum Beispiel über iCloud Drive oder AirDrop. Öffne in der Dateien-App den oben gezeigten App-Ordner.",
                @"Transfer the files, for example using iCloud Drive or AirDrop. In the Files app, open the app folder shown above."),
            SCPortGuideText(
                @"Kopiere den gesamten Inhalt des Mac-Ordners Data in den dortigen Ordner Data. Die Dateien gehören direkt hinein; vermeide einen zweiten Data-Ordner unter Data.",
                @"Copy everything inside the Mac's Data folder into the Data folder on your device. Place the files directly inside it; avoid creating another Data folder inside Data."),
            SCPortGuideText(
                @"Falls du ein ZIP übertragen hast, entpacke es zuerst und warte, bis alle Dateien vollständig auf dem Gerät verfügbar sind.",
                @"If you transferred a ZIP file, extract it first and wait until every file is fully available on the device.")
        ]]];
    }

    [stack addArrangedSubview:[self card:SCPortGuideText(@"Packs ergänzen – jetzt oder später", @"Add packs now or later") paragraphs:@[
        SCPortGuideText(
            @"Das funktioniert mit beiden Exportarten. Beende das Spiel vor dem Kopieren vollständig.",
            @"This works with both export modes. Quit the game completely before copying files."),
        SCPortGuideText(
            @"Auf dem Mac liegt der vollständige Pack-Ordner im Ordner „The Sims 4 Packs“ neben der Spiel-App. Kopiere den gewünschten Unterordner in Dateien nach The Sims 4 Packs/<Pack-ID>.",
            @"On your Mac, the complete pack folder is inside The Sims 4 Packs, next to the game app. In Files, copy the pack's folder to The Sims 4 Packs/<Pack-ID>."),
        SCPortGuideText(
            @"Öffne außerdem The Sims 4.app → Paketinhalt zeigen → Contents → Delta. Kopiere den zugehörigen Delta-Unterordner in Dateien nach Delta/<Pack-ID>.",
            @"Also open The Sims 4.app → Show Package Contents → Contents → Delta. In Files, copy the matching Delta folder to Delta/<Pack-ID>."),
        SCPortGuideText(
            @"Beispiel: The Sims 4 Packs/EP01 und Delta/EP01. EP01 ist nur ein Beispiel; verwende in beiden Ordnern dieselbe Pack-ID.",
            @"For example: The Sims 4 Packs/EP01 and Delta/EP01. EP01 is only an example; use the same pack ID for both folders."),
        SCPortGuideText(
            @"Jedes zusätzliche Pack braucht beide vollständigen, zusammenpassenden Ordner für Spielversion 1.129.39.1230. Ein Delta-Ordner allein reicht nicht. Bereits in der IPA enthaltene Packs haben Vorrang; um sie zu ersetzen, erstelle eine neue IPA.",
            @"Every additional pack needs both complete, matching folders for game version 1.129.39.1230. A Delta folder alone is not enough. Packs already included in the IPA take priority; create a new IPA to replace them.")
    ]]];

    [stack addArrangedSubview:[self card:SCPortGuideText(@"Nach dem Kopieren", @"After copying") paragraphs:@[
        SCPortGuideText(
            @"Warte, bis jede Übertragung abgeschlossen ist. Schließe die App im App-Umschalter und öffne sie neu. Die Inhalte werden beim nächsten Start geprüft.",
            @"Wait until every transfer finishes. Close the app in the App Switcher, then reopen it. The contents will be checked on the next launch."),
        SCPortGuideText(
            @"Falls Dateien fehlen oder nicht zusammenpassen, bleibt der Spielstart angehalten. Prüfe dann das genannte Pack und dessen Delta-Ordner; ein erneuter Start übernimmt erst den fertigen Stand.",
            @"If files are missing or do not match, the game will not start. Check the named pack and its Delta folder, finish copying, then restart to load the completed contents.")
    ]]];

    [stack addArrangedSubview:[self card:SCPortGuideText(@"Neue Pack-Ordner werden erkannt", @"New pack folders are detected") paragraphs:@[
        SCPortGuideText(
            @"Du musst neue Packs nicht einzeln in der App eintragen. Unterstützte Pack-IDs werden beim nächsten Start aus den kopierten Ordnern erkannt; Kennung, Dateistruktur und Versionen müssen zusammenpassen.",
            @"You do not need to register each new pack in the app. Supported pack IDs are detected from the copied folders on the next launch; the ID, file structure and versions must match."),
        SCPortGuideText(
            @"Kennt die enthaltene Spielversion eine Pack-ID noch nicht oder verlangt das Pack eine andere Spielversion, zeigt die App den Grund an. Dafür brauchst du ein aktualisiertes, passendes Port-Profil.",
            @"If the included game version does not recognize a pack ID, or a pack requires a different game version, the app explains why. You will need an updated, compatible port profile."),
        SCPortGuideText(
            @"Für neue Packs ohne hinterlegtes Dateiinventar werden Struktur und Version geprüft. Kopiere deshalb immer die vollständigen Originalordner; diese Prüfung kann nicht jede ausgelassene Zusatzdatei erkennen.",
            @"For new packs without a recorded file inventory, the structure and version are checked. Always copy the complete original folders: this check cannot detect every missing additional file.")
    ]]];

    [stack addArrangedSubview:[self card:SCPortGuideText(@"Spielstände und Mods bleiben getrennt", @"Saves and mods stay separate") paragraphs:@[
        SCPortGuideText(
            @"Deine Spielstände liegen unter Electronic Arts/The Sims 4/saves, deine Mods unter Electronic Arts/The Sims 4/Mods. „Die Sims 4“ ist die deutsche Verknüpfung auf denselben Spielordner.",
            @"Your saves are in Electronic Arts/The Sims 4/saves, and your mods are in Electronic Arts/The Sims 4/Mods. Die Sims 4 is the German link to the same game folder."),
        SCPortGuideText(
            @"Ersetze diese Ordner beim Import von Data oder Packs nicht. Sichere vorhandene Spielstände, bevor du Inhalte entfernst oder austauschst.",
            @"Do not replace these folders when importing Data or packs. Back up existing saves before removing or replacing content.")
    ]]];

    UIButton *done = [UIButton buttonWithType:UIButtonTypeSystem];
    [done setTitle:SCPortGuideText(@"Verstanden – zurück", @"Got it — go back") forState:UIControlStateNormal];
    done.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    done.titleLabel.adjustsFontForContentSizeCategory = YES;
    done.titleLabel.numberOfLines = 0;
    done.titleLabel.textAlignment = NSTextAlignmentCenter;
    done.contentEdgeInsets = UIEdgeInsetsMake(14, 16, 14, 16);
    [done.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    done.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    done.layer.cornerRadius = 12;
    [done addTarget:self action:@selector(closeGuide) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:done];
}

- (void)closeGuide {
    [self dismissViewControllerAnimated:!UIAccessibilityIsReduceMotionEnabled() completion:nil];
}

@end

// The caller passes the native host controller, including its pre-game recovery
// screen. Existing native modals are respected instead of replaced or dismissed.
static inline void PortContentGuidePresent(UIViewController *presenter, BOOL embeddedBase) {
    if (!NSThread.isMainThread) {
        __weak UIViewController *weakPresenter = presenter;
        dispatch_async(dispatch_get_main_queue(), ^{
            PortContentGuidePresent(weakPresenter, embeddedBase);
        });
        return;
    }
    if (!presenter || !presenter.view.window || presenter.presentedViewController ||
        presenter.isBeingPresented || presenter.isBeingDismissed) return;
    SCPortContentGuideController *guide = [[SCPortContentGuideController alloc] initWithEmbeddedBase:embeddedBase];
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:guide];
    navigation.modalPresentationStyle = UIModalPresentationFormSheet;
    navigation.preferredContentSize = CGSizeMake(620, 740);
    [presenter presentViewController:navigation animated:!UIAccessibilityIsReduceMotionEnabled() completion:nil];
}

#endif
