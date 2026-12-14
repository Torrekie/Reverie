#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// A missing ledger reads as an empty dictionary. Storage failures return nil.
FOUNDATION_EXPORT NSDictionary<NSString *, NSDictionary *> * _Nullable SGRegionStoreRead(NSURL * _Nullable directory);

// Return YES from change to commit. The block runs with the ledger lock held.
FOUNDATION_EXPORT BOOL SGRegionStoreChange(NSURL * _Nullable directory,
    BOOL (^change)(NSMutableDictionary<NSString *, NSDictionary *> *records));

NS_ASSUME_NONNULL_END
