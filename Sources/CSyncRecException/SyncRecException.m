#import "include/SyncRecException.h"

NSString * const SyncRecExceptionDomain = @"com.syncrec.objc-exception";

NSError * _Nullable SyncRecCatchException(void (NS_NOESCAPE ^block)(void)) {
    @try {
        block();
        return nil;
    } @catch (NSException *exception) {
        // `reason` — то, ради чего всё и затевалось: именно там лежит
        // «required condition is false: format.sampleRate == hwFormat...».
        // В .ips эта строка не сохраняется, так что без перехвата причина
        // краша так и осталась бы неизвестной.
        NSString *description = exception.reason ?: exception.name ?: @"неизвестное исключение";
        return [NSError errorWithDomain:SyncRecExceptionDomain
                                   code:0
                               userInfo:@{ NSLocalizedDescriptionKey: description,
                                           @"exceptionName": exception.name ?: @"" }];
    }
}
