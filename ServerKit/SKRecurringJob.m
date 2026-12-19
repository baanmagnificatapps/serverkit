#import "../Platform/SKJSON.h"
#import "SKRecurringJob.h"

NSString * const SKRecurringJobErrorDomain = @"ServerKit.RecurringJob";

static NSError *SKRecurringJobError(SKRecurringJobErrorCode code, NSString *message) {
    return [NSError errorWithDomain:SKRecurringJobErrorDomain
                               code:code
                           userInfo:@{ NSLocalizedDescriptionKey: message ?: @"Recurring job error." }];
}

static NSString *SKTrim(NSString *string) {
    return [string stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

@interface SKCronField : NSObject
@property (nonatomic, strong) NSIndexSet *values;
@property (nonatomic, assign) BOOL wildcard;
@end

@implementation SKCronField
@end

@interface SKCronSchedule ()
@property (nonatomic, copy, readwrite) NSString *expression;
@property (nonatomic, strong) NSArray<SKCronField *> *fields;
@property (nonatomic, strong) NSCalendar *calendar;
@end

@implementation SKCronSchedule

+ (instancetype)scheduleWithExpression:(NSString *)expression error:(NSError **)error {
    NSArray<NSString *> *parts = [SKTrim(expression ?: @"") componentsSeparatedByCharactersInSet:
                                  [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSMutableArray<NSString *> *fields = [NSMutableArray array];
    for (NSString *part in parts) {
        if (part.length > 0) {
            [fields addObject:part];
        }
    }

    if (fields.count != 6) {
        if (error != NULL) {
            *error = SKRecurringJobError(SKRecurringJobErrorInvalidCronExpression,
                                         @"Recurring schedules must use six cron fields: second minute hour day-of-month month day-of-week.");
        }
        return nil;
    }

    NSArray<NSNumber *> *minimums = @[ @0, @0, @0, @1, @1, @0 ];
    NSArray<NSNumber *> *maximums = @[ @59, @59, @23, @31, @12, @7 ];
    NSMutableArray<SKCronField *> *parsedFields = [NSMutableArray array];
    for (NSUInteger index = 0; index < fields.count; index += 1) {
        SKCronField *field = [self parseField:fields[index]
                                      minimum:minimums[index].integerValue
                                      maximum:maximums[index].integerValue
                                        error:error];
        if (field == nil) {
            return nil;
        }
        [parsedFields addObject:field];
    }

    SKCronSchedule *schedule = [[self alloc] init];
    schedule.expression = [expression copy];
    schedule.fields = parsedFields;
    schedule.calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    schedule.calendar.timeZone = [NSTimeZone localTimeZone];
    return schedule;
}

+ (SKCronField *)parseField:(NSString *)field
                    minimum:(NSInteger)minimum
                    maximum:(NSInteger)maximum
                      error:(NSError **)error {
    NSMutableIndexSet *values = [NSMutableIndexSet indexSet];
    BOOL wildcard = NO;
    NSArray<NSString *> *segments = [field componentsSeparatedByString:@","];
    for (NSString *rawSegment in segments) {
        NSString *segment = SKTrim(rawSegment);
        if (segment.length == 0) {
            if (error != NULL) {
                *error = SKRecurringJobError(SKRecurringJobErrorInvalidCronExpression,
                                             @"Cron fields cannot contain empty list segments.");
            }
            return nil;
        }

        NSArray<NSString *> *stepParts = [segment componentsSeparatedByString:@"/"];
        if (stepParts.count > 2) {
            if (error != NULL) {
                *error = SKRecurringJobError(SKRecurringJobErrorInvalidCronExpression,
                                             @"Cron fields can contain at most one step marker.");
            }
            return nil;
        }

        NSInteger step = 1;
        if (stepParts.count == 2) {
            step = [stepParts[1] integerValue];
            if (step <= 0) {
                if (error != NULL) {
                    *error = SKRecurringJobError(SKRecurringJobErrorInvalidCronExpression,
                                                 @"Cron field step must be greater than zero.");
                }
                return nil;
            }
        }

        NSString *rangePart = SKTrim(stepParts[0]);
        NSInteger start = minimum;
        NSInteger end = maximum;
        if ([rangePart isEqualToString:@"*"]) {
            wildcard = YES;
        } else {
            NSArray<NSString *> *range = [rangePart componentsSeparatedByString:@"-"];
            if (range.count == 1) {
                start = [rangePart integerValue];
                end = start;
            } else if (range.count == 2) {
                start = [SKTrim(range[0]) integerValue];
                end = [SKTrim(range[1]) integerValue];
            } else {
                if (error != NULL) {
                    *error = SKRecurringJobError(SKRecurringJobErrorInvalidCronExpression,
                                                 @"Cron field range is invalid.");
                }
                return nil;
            }
        }

        if (start < minimum || end > maximum || start > end) {
            if (error != NULL) {
                *error = SKRecurringJobError(SKRecurringJobErrorInvalidCronExpression,
                                             @"Cron field value is out of range.");
            }
            return nil;
        }

        for (NSInteger value = start; value <= end; value += step) {
            NSUInteger normalized = (maximum == 7 && value == 7) ? 0 : (NSUInteger)value;
            [values addIndex:normalized];
        }
    }

    SKCronField *parsed = [[SKCronField alloc] init];
    parsed.values = values;
    parsed.wildcard = wildcard && values.count == (NSUInteger)(maximum - minimum + 1);
    return parsed;
}

- (BOOL)matchesDate:(NSDate *)date {
    NSDateComponents *components = [self.calendar components:(NSCalendarUnitSecond |
                                                             NSCalendarUnitMinute |
                                                             NSCalendarUnitHour |
                                                             NSCalendarUnitDay |
                                                             NSCalendarUnitMonth |
                                                             NSCalendarUnitWeekday)
                                                   fromDate:date];
    NSUInteger weekday = components.weekday == 1 ? 0 : (NSUInteger)(components.weekday - 1);
    NSArray<NSNumber *> *values = @[
        @(components.second),
        @(components.minute),
        @(components.hour),
        @(components.day),
        @(components.month),
        @(weekday)
    ];

    for (NSUInteger index = 0; index < self.fields.count; index += 1) {
        if (![self.fields[index].values containsIndex:values[index].unsignedIntegerValue]) {
            return NO;
        }
    }
    return YES;
}

- (NSArray<NSDate *> *)occurrencesAfterDate:(NSDate *)fromDate throughDate:(NSDate *)throughDate {
    if ([throughDate compare:fromDate] != NSOrderedDescending) {
        return @[];
    }

    NSDate *cursor = [NSDate dateWithTimeInterval:1.0 sinceDate:fromDate];
    NSTimeInterval rounded = floor([cursor timeIntervalSinceReferenceDate]);
    cursor = [NSDate dateWithTimeIntervalSinceReferenceDate:rounded];

    NSMutableArray<NSDate *> *dates = [NSMutableArray array];
    while ([cursor compare:throughDate] != NSOrderedDescending) {
        if ([self matchesDate:cursor]) {
            [dates addObject:cursor];
        }
        cursor = [cursor dateByAddingTimeInterval:1.0];
    }
    return dates;
}

@end

@implementation SKRecurringJobDefinition

- (instancetype)initWithKey:(NSString *)key
                    jobName:(NSString *)jobName
                   schedule:(NSString *)schedule
                  arguments:(NSDictionary<NSString *, id> *)arguments
                  queueName:(NSString *)queueName
                   priority:(NSInteger)priority
                maxAttempts:(NSUInteger)maxAttempts
                     active:(BOOL)active {
    if (key.length == 0 || jobName.length == 0 || schedule.length == 0) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Recurring jobs require key, job name, and schedule."];
    }

    self = [super init];
    if (self) {
        _key = [key copy];
        _jobName = [jobName copy];
        _schedule = [schedule copy];
        _arguments = [arguments copy] ?: @{};
        _queueName = queueName.length > 0 ? [queueName copy] : @"default";
        _priority = priority;
        _maxAttempts = MAX((NSUInteger)1, maxAttempts);
        _active = active;
    }
    return self;
}

@end

@implementation SKRecurringJobScheduler

- (instancetype)initWithStore:(id<SKRecurringJobStore>)store
            configurationPath:(NSString *)configurationPath
              environmentName:(NSString *)environmentName {
    if (store == nil || configurationPath.length == 0 || environmentName.length == 0) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Recurring job scheduler requires a store, configuration path, and environment."];
    }

    self = [super init];
    if (self) {
        _store = store;
        _configurationPath = [configurationPath copy];
        _environmentName = [environmentName copy];
        _maximumCatchUpInterval = 3600.0;
        _logScheduling = YES;
    }
    return self;
}

- (NSArray<SKRecurringJobDefinition *> *)loadDefinitionsWithError:(NSError **)error {
#if defined(__APPLE__)
    NSData *data = [NSData dataWithContentsOfFile:self.configurationPath
                                          options:0
                                            error:error];
#else
    NSData *data = [NSData dataWithContentsOfFile:self.configurationPath];
    if (data == nil && error != NULL) {
        *error = SKRecurringJobError(SKRecurringJobErrorInvalidConfigurationFile,
                                     @"Recurring job configuration file could not be read.");
    }
#endif
    if (data == nil) {
        return nil;
    }

    NSError *parseError = nil;
    id root = SKJSONObjectWithData(data, &parseError);
    if (root == nil) {
        if (error != NULL) {
            *error = parseError ?: SKRecurringJobError(SKRecurringJobErrorInvalidConfigurationFile,
                                                       @"Recurring job configuration is not valid JSON.");
        }
        return nil;
    }

    if (![root isKindOfClass:[NSDictionary class]]) {
        if (error != NULL) {
            *error = SKRecurringJobError(SKRecurringJobErrorInvalidConfigurationFile,
                                         @"Recurring job JSON root must be an object keyed by environment name.");
        }
        return nil;
    }

    NSDictionary<NSString *, id> *environments = root;
    id environmentObject = environments[self.environmentName];
    if (environmentObject == nil) {
        return @[];
    }
    if (![environmentObject isKindOfClass:[NSDictionary class]]) {
        if (error != NULL) {
            *error = SKRecurringJobError(SKRecurringJobErrorInvalidConfigurationFile,
                                         [NSString stringWithFormat:@"Recurring job environment '%@' must be an object.",
                                          self.environmentName]);
        }
        return nil;
    }

    NSDictionary<NSString *, id> *records = environmentObject;
    NSMutableArray<SKRecurringJobDefinition *> *definitions = [NSMutableArray array];
    NSArray<NSString *> *sortedKeys = [[records allKeys] sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *key in sortedKeys) {
        id recordObject = records[key];
        if (![recordObject isKindOfClass:[NSDictionary class]]) {
            if (error != NULL) {
                *error = SKRecurringJobError(SKRecurringJobErrorInvalidConfigurationFile,
                                             [NSString stringWithFormat:@"Recurring job %@ must be an object.",
                                              key]);
            }
            return nil;
        }

        NSDictionary<NSString *, id> *record = recordObject;
        id jobNameObject = record[@"job_name"] ?: record[@"job"];
        NSString *jobName = [jobNameObject isKindOfClass:[NSString class]] ? jobNameObject : nil;
        if (jobName.length == 0 && [record[@"class"] isKindOfClass:[NSString class]]) {
            jobName = record[@"class"];
        }
        NSString *schedule = [record[@"schedule"] isKindOfClass:[NSString class]] ? record[@"schedule"] : nil;
        NSDictionary<NSString *, id> *arguments = [record[@"arguments"] isKindOfClass:[NSDictionary class]]
                                                    ? record[@"arguments"]
                                                    : @{};
        id queueNameObject = record[@"queue"] ?: record[@"queue_name"];
        NSString *queueName = [queueNameObject isKindOfClass:[NSString class]] ? queueNameObject : nil;
        if (queueName.length == 0) {
            queueName = @"default";
        }
        NSInteger priority = [record[@"priority"] respondsToSelector:@selector(integerValue)]
                               ? [record[@"priority"] integerValue]
                               : 0;
        NSUInteger maxAttempts = [record[@"max_attempts"] respondsToSelector:@selector(unsignedIntegerValue)]
                                  ? [record[@"max_attempts"] unsignedIntegerValue]
                                  : 1;
        BOOL active = [record[@"active"] respondsToSelector:@selector(boolValue)]
                       ? [record[@"active"] boolValue]
                       : YES;

        if (jobName.length == 0 || schedule.length == 0) {
            if (error != NULL) {
                *error = SKRecurringJobError(SKRecurringJobErrorInvalidDefinition,
                                             [NSString stringWithFormat:@"Recurring job %@ must declare both job_name and schedule.",
                                              key]);
            }
            return nil;
        }

        NSError *cronError = nil;
        if ([SKCronSchedule scheduleWithExpression:schedule error:&cronError] == nil) {
            if (error != NULL) {
                *error = cronError ?: SKRecurringJobError(SKRecurringJobErrorInvalidDefinition,
                                                          [NSString stringWithFormat:@"Recurring job %@ has an invalid schedule.",
                                                           key]);
            }
            return nil;
        }

        @try {
            SKRecurringJobDefinition *definition =
                [[SKRecurringJobDefinition alloc] initWithKey:key
                                                      jobName:jobName
                                                     schedule:schedule
                                                    arguments:arguments
                                                    queueName:queueName
                                                     priority:priority
                                                  maxAttempts:maxAttempts
                                                       active:active];
            [definitions addObject:definition];
        } @catch (NSException *exception) {
            if (error != NULL) {
                *error = SKRecurringJobError(SKRecurringJobErrorInvalidDefinition,
                                             [NSString stringWithFormat:@"Recurring job %@ is invalid: %@",
                                              key,
                                              exception.reason ?: @"unknown error"]);
            }
            return nil;
        }
    }

    return definitions;
}

- (BOOL)syncDefinitionsWithError:(NSError **)error {
    NSArray<SKRecurringJobDefinition *> *definitions = [self loadDefinitionsWithError:error];
    if (definitions == nil) {
        return NO;
    }
    if (![self.store ensureRecurringSchemaWithError:error]) {
        return NO;
    }
    for (SKRecurringJobDefinition *definition in definitions) {
        if (![self.store upsertRecurringJobDefinition:definition error:error]) {
            return NO;
        }
    }
    return YES;
}

- (BOOL)scheduleDueJobsFromDate:(NSDate *)fromDate
                    throughDate:(NSDate *)throughDate
                 scheduledCount:(NSUInteger *)scheduledCount
                          error:(NSError **)error {
    NSDate *start = fromDate ?: [NSDate dateWithTimeIntervalSinceNow:-self.maximumCatchUpInterval];
    NSDate *end = throughDate ?: [NSDate date];
    if ([end timeIntervalSinceDate:start] > self.maximumCatchUpInterval) {
        start = [end dateByAddingTimeInterval:-self.maximumCatchUpInterval];
    }

    NSArray<SKRecurringJobDefinition *> *definitions = [self loadDefinitionsWithError:error];
    if (definitions == nil) {
        return NO;
    }
    if (![self.store ensureRecurringSchemaWithError:error]) {
        return NO;
    }

    NSUInteger count = 0;
    for (SKRecurringJobDefinition *definition in definitions) {
        if (!definition.isActive) {
            continue;
        }
        if (![self.store upsertRecurringJobDefinition:definition error:error]) {
            return NO;
        }

        SKCronSchedule *schedule = [SKCronSchedule scheduleWithExpression:definition.schedule error:error];
        if (schedule == nil) {
            return NO;
        }
        for (NSDate *runAt in [schedule occurrencesAfterDate:start throughDate:end]) {
            if (![self.store scheduleRecurringJobExecutionForDefinition:definition
                                                                  runAt:runAt
                                                                  error:error]) {
                return NO;
            }
            count += 1;
            if (self.logScheduling) {
                NSLog(@"ServerKit scheduled recurring job %@ at %@",
                      definition.key,
                      runAt);
            }
        }
    }

    if (scheduledCount != NULL) {
        *scheduledCount = count;
    }
    return YES;
}

- (void)runUntilStopped:(BOOL (^)(void))shouldStop
           pollInterval:(NSTimeInterval)pollInterval {
    NSTimeInterval interval = MAX(0.25, pollInterval);
    NSDate *lastCheck = [NSDate dateWithTimeIntervalSinceNow:-interval];
    while (shouldStop == nil || !shouldStop()) {
        @autoreleasepool {
            NSDate *now = [NSDate date];
            NSError *error = nil;
            if (![self scheduleDueJobsFromDate:lastCheck
                                   throughDate:now
                                scheduledCount:NULL
                                         error:&error] && self.logScheduling) {
                NSLog(@"ServerKit recurring scheduler error: %@", error.localizedDescription);
            }
            lastCheck = now;
            [NSThread sleepForTimeInterval:interval];
        }
    }
}

@end
