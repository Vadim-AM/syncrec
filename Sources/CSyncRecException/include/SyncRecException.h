#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Выполняет блок, перехватывая Objective-C исключение.
///
/// Swift не умеет ловить NSException в принципе: необработанное исключение
/// доходит до std::terminate и убивает процесс. AVFoundation при этом бросает
/// их щедро — `installTapOnBus:` отвечает исключением на любой формат, который
/// узел не принимает, и живьём это трижды за двое суток роняло SyncRec прямо в
/// момент нажатия «Записать» (три .ips с идентичным стеком
/// MicCapture.attachEngine → InstallTapOnNode → objc_terminate).
///
/// Возвращает nil при штатном выполнении, иначе NSError с текстом исключения.
NSError * _Nullable SyncRecCatchException(void (NS_NOESCAPE ^ _Nonnull block)(void));

NS_ASSUME_NONNULL_END
