#import <Foundation/Foundation.h>

#if defined(__linux__)
@interface SKBlockOperation : NSBlockOperation
@end
#endif

static inline void SKAddBlockOperation(NSOperationQueue *queue, void (^ __unsafe_unretained work)(void)) {
#if defined(__linux__)
    [queue addOperation:[SKBlockOperation blockOperationWithBlock:work]];
#else
    [queue addOperationWithBlock:work];
#endif
}
