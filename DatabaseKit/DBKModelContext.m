#import "DBKModelContext.h"

#import "DBKResult.h"
#import "DBKRow.h"

NSString * const DBKModelContextErrorDomain = @"DatabaseKit.ModelContext";

static NSError *DBKModelContextError(DBKModelContextErrorCode code, NSString *message) {
    return [NSError errorWithDomain:DBKModelContextErrorDomain
                               code:code
                           userInfo:@{ NSLocalizedDescriptionKey: message ?: @"Model persistence failed." }];
}

static NSError *DBKModelContextUnderlyingError(DBKModelContextErrorCode code,
                                               NSString *message,
                                               NSError *underlyingError) {
    NSMutableDictionary *userInfo =
        [@{ NSLocalizedDescriptionKey: message ?: @"Model persistence failed." } mutableCopy];
    if (underlyingError != nil) {
        userInfo[NSUnderlyingErrorKey] = underlyingError;
    }
    return [NSError errorWithDomain:DBKModelContextErrorDomain code:code userInfo:userInfo];
}

static NSString *DBKModelContextExceptionMessage(NSException *exception) {
    NSString *name = exception.name ?: @"NSException";
    NSString *reason = exception.reason ?: @"Objective-C exception.";
    return [NSString stringWithFormat:@"%@: %@", name, reason];
}

static BOOL DBKModelContextIdentifierSegmentIsValid(NSString *identifier) {
    if (identifier.length == 0) {
        return NO;
    }
    NSCharacterSet *letters = [NSCharacterSet letterCharacterSet];
    NSCharacterSet *alphanumerics = [NSCharacterSet alphanumericCharacterSet];
    unichar first = [identifier characterAtIndex:0];
    if (first != '_' && ![letters characterIsMember:first]) {
        return NO;
    }
    for (NSUInteger index = 1; index < identifier.length; index += 1) {
        unichar character = [identifier characterAtIndex:index];
        if (character != '_' && ![alphanumerics characterIsMember:character]) {
            return NO;
        }
    }
    return YES;
}

static NSString *DBKModelContextQuotedIdentifier(NSString *identifier, BOOL allowQualified, NSError **error) {
    if (identifier.length == 0) {
        if (error != NULL) {
            *error = DBKModelContextError(DBKModelContextErrorInvalidIdentifier,
                                          @"Identifier cannot be empty.");
        }
        return nil;
    }
    NSArray<NSString *> *segments = [identifier componentsSeparatedByString:@"."];
    if (!allowQualified && segments.count != 1) {
        if (error != NULL) {
            *error = DBKModelContextError(DBKModelContextErrorInvalidIdentifier,
                                          [NSString stringWithFormat:@"Identifier '%@' cannot be qualified here.",
                                                                     identifier ?: @""]);
        }
        return nil;
    }
    if (segments.count == 0 || (segments.count > 2 && allowQualified)) {
        if (error != NULL) {
            *error = DBKModelContextError(DBKModelContextErrorInvalidIdentifier,
                                          [NSString stringWithFormat:@"Identifier '%@' is invalid.",
                                                                     identifier ?: @""]);
        }
        return nil;
    }

    NSMutableArray<NSString *> *quotedSegments = [NSMutableArray arrayWithCapacity:segments.count];
    for (NSString *segment in segments) {
        if (!DBKModelContextIdentifierSegmentIsValid(segment)) {
            if (error != NULL) {
                *error = DBKModelContextError(DBKModelContextErrorInvalidIdentifier,
                                              [NSString stringWithFormat:@"Identifier '%@' is invalid.",
                                                                         identifier ?: @""]);
            }
            return nil;
        }
        [quotedSegments addObject:[NSString stringWithFormat:@"\"%@\"", segment]];
    }
    return [quotedSegments componentsJoinedByString:@"."];
}

static NSString *DBKModelContextPlaceholder(NSUInteger index) {
    return [NSString stringWithFormat:@"$%lu", (unsigned long)index];
}

static id DBKModelContextParameterValue(id value) {
    return value == nil ? [NSNull null] : value;
}

static NSArray<NSString *> *DBKModelContextSortedColumns(NSDictionary<NSString *, NSString *> *mappings) {
    return [[mappings allKeys] sortedArrayUsingSelector:@selector(compare:)];
}

static NSSet<NSString *> *DBKModelContextWritableColumns(Class modelClass) {
    return [(Class<DBKPersistableModel>)modelClass writableColumns] ?: [NSSet set];
}

static NSSet<NSString *> *DBKModelContextScopeColumns(Class modelClass) {
    return [(Class<DBKPersistableModel>)modelClass persistenceScopeColumns] ?: [NSSet set];
}

@interface DBKModelContext ()
@property (nonatomic, strong, readwrite) id<DBKDatabase> database;
@end

@implementation DBKModelContext

- (instancetype)initWithDatabase:(id<DBKDatabase>)database {
    if (database == nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"DBKModelContext requires a database."];
    }
    self = [super init];
    if (self) {
        _database = database;
    }
    return self;
}

- (BOOL)save:(id<DBKPersistableModel>)model error:(NSError **)error {
    return [self save:model deadline:[NSDate distantFuture] error:error];
}

- (BOOL)save:(id<DBKPersistableModel>)model
    deadline:(NSDate *)deadline
       error:(NSError **)error {
    if (![self validatePersistableModel:model error:error]) {
        return NO;
    }

    NSError *callbackError = nil;
    if (![self callBeforeSaveForModel:model error:&callbackError]) {
        if (error != NULL) {
            *error = callbackError;
        }
        return NO;
    }

    NSError *writeError = nil;
    BOOL ok = [self saveValidatedModel:model deadline:deadline error:&writeError];
    if (!ok) {
        [self callSaveFailedForModel:model error:writeError];
        if (error != NULL) {
            *error = writeError;
        }
        return NO;
    }

    [self callAfterSaveForModel:model];
    return YES;
}

- (BOOL)deleteModel:(id<DBKPersistableModel>)model error:(NSError **)error {
    return [self deleteModel:model deadline:[NSDate distantFuture] error:error];
}

- (BOOL)deleteModel:(id<DBKPersistableModel>)model
           deadline:(NSDate *)deadline
              error:(NSError **)error {
    if (![self validatePersistableModel:model error:error]) {
        return NO;
    }

    NSError *callbackError = nil;
    if (![self callBeforeDeleteForModel:model error:&callbackError]) {
        if (error != NULL) {
            *error = callbackError;
        }
        return NO;
    }

    NSError *deleteError = nil;
    BOOL ok = [self deleteValidatedModel:model deadline:deadline error:&deleteError];
    if (!ok) {
        [self callDeleteFailedForModel:model error:deleteError];
        if (error != NULL) {
            *error = deleteError;
        }
        return NO;
    }

    [self callAfterDeleteForModel:model];
    return YES;
}

- (BOOL)validatePersistableModel:(id<DBKPersistableModel>)model error:(NSError **)error {
    if (model == nil || ![[model class] conformsToProtocol:@protocol(DBKPersistableModel)]) {
        if (error != NULL) {
            *error = DBKModelContextError(DBKModelContextErrorInvalidModel,
                                          @"Model must conform to DBKPersistableModel.");
        }
        return NO;
    }

    Class modelClass = [model class];
    if (![modelClass respondsToSelector:@selector(tableName)] ||
        ![modelClass respondsToSelector:@selector(columnMappings)] ||
        ![modelClass respondsToSelector:@selector(primaryKeyColumn)] ||
        ![modelClass respondsToSelector:@selector(writableColumns)] ||
        ![modelClass respondsToSelector:@selector(persistenceScopeColumns)]) {
        if (error != NULL) {
            *error = DBKModelContextError(
                DBKModelContextErrorInvalidModel,
                @"Persistable models must explicitly implement table, mapping, primary-key, writable-column, and persistence-scope metadata.");
        }
        return NO;
    }

    NSDictionary<NSString *, NSString *> *mappings = [modelClass columnMappings];
    NSString *primaryKeyColumn = [modelClass primaryKeyColumn];
    if (![mappings isKindOfClass:[NSDictionary class]] ||
        ![primaryKeyColumn isKindOfClass:[NSString class]]) {
        if (error != NULL) {
            *error = DBKModelContextError(DBKModelContextErrorInvalidModel,
                                          @"Persistable model metadata has invalid types.");
        }
        return NO;
    }
    if (mappings[primaryKeyColumn].length == 0) {
        if (error != NULL) {
            *error = DBKModelContextError(DBKModelContextErrorMissingPrimaryKeyMapping,
                                          @"Primary key column must be present in columnMappings.");
        }
        return NO;
    }
    NSSet<NSString *> *mappedColumns = [NSSet setWithArray:mappings.allKeys];
    NSSet<NSString *> *writableColumns = DBKModelContextWritableColumns(modelClass);
    NSSet<NSString *> *scopeColumns = DBKModelContextScopeColumns(modelClass);
    if (![writableColumns isKindOfClass:[NSSet class]] ||
        ![scopeColumns isKindOfClass:[NSSet class]]) {
        if (error != NULL) {
            *error = DBKModelContextError(DBKModelContextErrorInvalidModel,
                                          @"Writable and persistence-scope metadata must be sets.");
        }
        return NO;
    }
    if (![writableColumns isSubsetOfSet:mappedColumns] ||
        [writableColumns containsObject:primaryKeyColumn] ||
        ![scopeColumns isSubsetOfSet:mappedColumns] ||
        [scopeColumns containsObject:primaryKeyColumn]) {
        if (error != NULL) {
            *error = DBKModelContextError(DBKModelContextErrorInvalidModel,
                                          @"Writable and persistence-scope columns must be mapped and cannot include the primary key.");
        }
        return NO;
    }
    return YES;
}

- (BOOL)saveValidatedModel:(id<DBKPersistableModel>)model
                  deadline:(NSDate *)deadline
                     error:(NSError **)error {
    NSString *primaryKeyColumn = [[model class] primaryKeyColumn];
    NSString *primaryKeyProperty = [[model class] columnMappings][primaryKeyColumn];
    NSError *valueError = nil;
    id primaryKeyValue = [self valueForProperty:primaryKeyProperty model:model error:&valueError];
    if (valueError != nil) {
        if (error != NULL) {
            *error = valueError;
        }
        return NO;
    }
    if (primaryKeyValue == nil || primaryKeyValue == [NSNull null]) {
        return [self insertModel:model deadline:deadline error:error];
    }
    return [self updateModel:model
             primaryKeyValue:primaryKeyValue
                    deadline:deadline
                       error:error];
}

- (BOOL)insertModel:(id<DBKPersistableModel>)model
           deadline:(NSDate *)deadline
              error:(NSError **)error {
    Class modelClass = [model class];
    NSDictionary<NSString *, NSString *> *mappings = [modelClass columnMappings];
    NSString *primaryKeyColumn = [modelClass primaryKeyColumn];
    NSSet<NSString *> *writableColumns = DBKModelContextWritableColumns(modelClass);
    NSError *identifierError = nil;
    NSString *table = DBKModelContextQuotedIdentifier([modelClass tableName], YES, &identifierError);
    if (table == nil) {
        if (error != NULL) {
            *error = identifierError;
        }
        return NO;
    }

    NSArray<NSString *> *columns = DBKModelContextSortedColumns(mappings);
    NSMutableArray<NSString *> *insertColumns = [NSMutableArray array];
    NSMutableArray<NSString *> *placeholders = [NSMutableArray array];
    NSMutableArray *parameters = [NSMutableArray array];
    NSMutableArray<NSString *> *returningColumns = [NSMutableArray arrayWithCapacity:columns.count];

    for (NSString *column in columns) {
        NSString *quotedColumn = DBKModelContextQuotedIdentifier(column, NO, &identifierError);
        if (quotedColumn == nil) {
            if (error != NULL) {
                *error = identifierError;
            }
            return NO;
        }
        [returningColumns addObject:quotedColumn];
        if ([column isEqualToString:primaryKeyColumn]) {
            continue;
        }
        if (![writableColumns containsObject:column]) {
            continue;
        }
        NSError *valueError = nil;
        id value = [self valueForProperty:mappings[column] model:model error:&valueError];
        if (valueError != nil) {
            if (error != NULL) {
                *error = valueError;
            }
            return NO;
        }
        if (value == nil || value == [NSNull null]) {
            continue;
        }
        [insertColumns addObject:quotedColumn];
        [parameters addObject:value];
        [placeholders addObject:DBKModelContextPlaceholder(parameters.count)];
    }

    NSString *sql = nil;
    if (insertColumns.count == 0) {
        sql = [NSString stringWithFormat:@"INSERT INTO %@ DEFAULT VALUES RETURNING %@",
                                         table,
                                         [returningColumns componentsJoinedByString:@", "]];
    } else {
        sql = [NSString stringWithFormat:@"INSERT INTO %@ (%@) VALUES (%@) RETURNING %@",
                                         table,
                                         [insertColumns componentsJoinedByString:@", "],
                                         [placeholders componentsJoinedByString:@", "],
                                         [returningColumns componentsJoinedByString:@", "]];
    }

    return [self executePersistenceSQL:sql
                            parameters:parameters
                                 model:model
                              deadline:deadline
                                 error:error];
}

- (BOOL)updateModel:(id<DBKPersistableModel>)model
    primaryKeyValue:(id)primaryKeyValue
           deadline:(NSDate *)deadline
              error:(NSError **)error {
    Class modelClass = [model class];
    NSDictionary<NSString *, NSString *> *mappings = [modelClass columnMappings];
    NSString *primaryKeyColumn = [modelClass primaryKeyColumn];
    NSSet<NSString *> *writableColumns = DBKModelContextWritableColumns(modelClass);
    NSArray<NSString *> *scopeColumns =
        [[DBKModelContextScopeColumns(modelClass) allObjects]
            sortedArrayUsingSelector:@selector(compare:)];
    NSError *identifierError = nil;
    NSString *table = DBKModelContextQuotedIdentifier([modelClass tableName], YES, &identifierError);
    if (table == nil) {
        if (error != NULL) {
            *error = identifierError;
        }
        return NO;
    }

    NSArray<NSString *> *columns = DBKModelContextSortedColumns(mappings);
    NSMutableArray<NSString *> *assignments = [NSMutableArray array];
    NSMutableArray *parameters = [NSMutableArray array];
    NSMutableArray<NSString *> *returningColumns = [NSMutableArray arrayWithCapacity:columns.count];
    NSString *quotedPrimaryKeyColumn = nil;

    for (NSString *column in columns) {
        NSString *quotedColumn = DBKModelContextQuotedIdentifier(column, NO, &identifierError);
        if (quotedColumn == nil) {
            if (error != NULL) {
                *error = identifierError;
            }
            return NO;
        }
        [returningColumns addObject:quotedColumn];
        if ([column isEqualToString:primaryKeyColumn]) {
            quotedPrimaryKeyColumn = quotedColumn;
            continue;
        }
        if (![writableColumns containsObject:column]) {
            continue;
        }
        NSError *valueError = nil;
        id value = [self valueForProperty:mappings[column] model:model error:&valueError];
        if (valueError != nil) {
            if (error != NULL) {
                *error = valueError;
            }
            return NO;
        }
        [parameters addObject:DBKModelContextParameterValue(value)];
        [assignments addObject:[NSString stringWithFormat:@"%@ = %@",
                                                          quotedColumn,
                                                          DBKModelContextPlaceholder(parameters.count)]];
    }

    if (assignments.count == 0) {
        if (error != NULL) {
            *error = DBKModelContextError(DBKModelContextErrorInvalidModel,
                                          @"Persistable model must map at least one non-primary-key column.");
        }
        return NO;
    }

    NSMutableArray<NSString *> *predicates = [NSMutableArray array];
    [parameters addObject:primaryKeyValue];
    [predicates addObject:[NSString stringWithFormat:@"%@ = %@",
                                                     quotedPrimaryKeyColumn,
                                                     DBKModelContextPlaceholder(parameters.count)]];
    for (NSString *scopeColumn in scopeColumns) {
        NSString *quotedScope = DBKModelContextQuotedIdentifier(scopeColumn, NO, &identifierError);
        NSError *scopeValueError = nil;
        id scopeValue = [self valueForProperty:mappings[scopeColumn]
                                         model:model
                                         error:&scopeValueError];
        if (quotedScope == nil || scopeValueError != nil ||
            scopeValue == nil || scopeValue == [NSNull null]) {
            if (error != NULL) {
                *error = scopeValueError ?: identifierError ?:
                    DBKModelContextError(DBKModelContextErrorInvalidModel,
                                         @"Persistence-scope values cannot be nil.");
            }
            return NO;
        }
        [parameters addObject:scopeValue];
        [predicates addObject:[NSString stringWithFormat:@"%@ = %@",
                                                        quotedScope,
                                                        DBKModelContextPlaceholder(parameters.count)]];
    }
    NSString *sql = [NSString stringWithFormat:@"UPDATE %@ SET %@ WHERE %@ RETURNING %@",
                                               table,
                                               [assignments componentsJoinedByString:@", "],
                                               [predicates componentsJoinedByString:@" AND "],
                                               [returningColumns componentsJoinedByString:@", "]];
    return [self executePersistenceSQL:sql
                            parameters:parameters
                                 model:model
                              deadline:deadline
                                 error:error];
}

- (BOOL)deleteValidatedModel:(id<DBKPersistableModel>)model
                    deadline:(NSDate *)deadline
                       error:(NSError **)error {
    Class modelClass = [model class];
    NSDictionary<NSString *, NSString *> *mappings = [modelClass columnMappings];
    NSString *primaryKeyColumn = [modelClass primaryKeyColumn];
    NSString *primaryKeyProperty = mappings[primaryKeyColumn];
    NSError *valueError = nil;
    id primaryKeyValue = [self valueForProperty:primaryKeyProperty model:model error:&valueError];
    if (valueError != nil) {
        if (error != NULL) {
            *error = valueError;
        }
        return NO;
    }
    if (primaryKeyValue == nil || primaryKeyValue == [NSNull null]) {
        if (error != NULL) {
            *error = DBKModelContextError(DBKModelContextErrorInvalidModel,
                                          @"Cannot delete a model without a primary key value.");
        }
        return NO;
    }

    NSError *identifierError = nil;
    NSString *table = DBKModelContextQuotedIdentifier([modelClass tableName], YES, &identifierError);
    NSString *quotedPrimaryKeyColumn = DBKModelContextQuotedIdentifier(primaryKeyColumn, NO, &identifierError);
    if (table == nil || quotedPrimaryKeyColumn == nil) {
        if (error != NULL) {
            *error = identifierError;
        }
        return NO;
    }

    NSMutableArray *parameters = [NSMutableArray arrayWithObject:primaryKeyValue];
    NSMutableArray<NSString *> *predicates = [NSMutableArray arrayWithObject:
        [NSString stringWithFormat:@"%@ = $1", quotedPrimaryKeyColumn]];
    NSArray<NSString *> *scopeColumns =
        [[DBKModelContextScopeColumns(modelClass) allObjects]
            sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *scopeColumn in scopeColumns) {
        NSString *quotedScope = DBKModelContextQuotedIdentifier(scopeColumn, NO, &identifierError);
        NSError *scopeValueError = nil;
        id scopeValue = [self valueForProperty:mappings[scopeColumn]
                                         model:model
                                         error:&scopeValueError];
        if (quotedScope == nil || scopeValueError != nil ||
            scopeValue == nil || scopeValue == [NSNull null]) {
            if (error != NULL) {
                *error = scopeValueError ?: identifierError ?:
                    DBKModelContextError(DBKModelContextErrorInvalidModel,
                                         @"Persistence-scope values cannot be nil.");
            }
            return NO;
        }
        [parameters addObject:scopeValue];
        [predicates addObject:[NSString stringWithFormat:@"%@ = %@",
                                                        quotedScope,
                                                        DBKModelContextPlaceholder(parameters.count)]];
    }
    NSString *sql = [NSString stringWithFormat:@"DELETE FROM %@ WHERE %@ RETURNING %@",
                                               table,
                                               [predicates componentsJoinedByString:@" AND "],
                                               quotedPrimaryKeyColumn];
    DBKResult *result = [self executeSQL:sql
                              parameters:parameters
                                deadline:deadline
                                   error:error];
    if (result == nil) {
        return NO;
    }
    if (result.rows.count == 0) {
        if (error != NULL) {
            *error = DBKModelContextError(DBKModelContextErrorRecordNotFound,
                                          @"No database row matched the model primary key.");
        }
        return NO;
    }
    return YES;
}

- (BOOL)executePersistenceSQL:(NSString *)sql
                   parameters:(NSArray *)parameters
                        model:(id<DBKPersistableModel>)model
                     deadline:(NSDate *)deadline
                        error:(NSError **)error {
    NSError *databaseError = nil;
    DBKResult *result = [self executeSQL:sql
                              parameters:parameters
                                deadline:deadline
                                   error:&databaseError];
    if (result == nil) {
        if (error != NULL) {
            *error = [databaseError.domain isEqualToString:DBKModelContextErrorDomain]
                       ? databaseError
                       : DBKModelContextUnderlyingError(DBKModelContextErrorDatabaseWriteFailed,
                                                       @"Database write failed.",
                                                       databaseError);
        }
        return NO;
    }
    if (result.rows.count == 0) {
        if (error != NULL) {
            *error = DBKModelContextError(DBKModelContextErrorRecordNotFound,
                                          @"No database row was returned for the persisted model.");
        }
        return NO;
    }
    NSError *mappingError = nil;
    if (![self applyRow:result.rows.firstObject toModel:model error:&mappingError]) {
        if (error != NULL) {
            *error = DBKModelContextUnderlyingError(DBKModelContextErrorMappingFailed,
                                                    @"Could not map persisted row back to model.",
                                                    mappingError);
        }
        return NO;
    }
    return YES;
}

- (DBKResult *)executeSQL:(NSString *)sql
               parameters:(NSArray *)parameters
                 deadline:(NSDate *)deadline
                    error:(NSError **)error {
    if (deadline.timeIntervalSinceNow <= 0.0) {
        if (error != NULL) {
            *error = DBKModelContextError(DBKModelContextErrorDatabaseWriteFailed,
                                          @"Model persistence deadline has expired.");
        }
        return nil;
    }
    if ([self.database conformsToProtocol:@protocol(DBKDeadlineDatabase)]) {
        return [(id<DBKDeadlineDatabase>)self.database execute:sql
                                                   parameters:parameters
                                                     deadline:deadline
                                                        error:error];
    }
    if (![deadline isEqualToDate:[NSDate distantFuture]]) {
        if (error != NULL) {
            *error = DBKModelContextError(DBKModelContextErrorDeadlineUnsupported,
                                          @"The configured database cannot enforce model persistence deadlines.");
        }
        return nil;
    }
    return [self.database execute:sql parameters:parameters error:error];
}

- (BOOL)applyRow:(DBKRow *)row toModel:(id<DBKPersistableModel>)model error:(NSError **)error {
    NSDictionary<NSString *, NSString *> *mappings = [[model class] columnMappings];
    @try {
        [mappings enumerateKeysAndObjectsUsingBlock:^(NSString *column,
                                                      NSString *property,
                                                      BOOL *stop) {
            if (column.length == 0 || property.length == 0) {
                return;
            }
            id value = [row valueForColumn:column];
            if (value != nil) {
                [(id)model setValue:value forKey:property];
            }
        }];
    } @catch (NSException *exception) {
        if (error != NULL) {
            *error = DBKModelContextError(DBKModelContextErrorMappingFailed,
                                          DBKModelContextExceptionMessage(exception));
        }
        return NO;
    }
    return YES;
}

- (id)valueForProperty:(NSString *)property model:(id)model error:(NSError **)error {
    @try {
        return [(id)model valueForKey:property];
    } @catch (NSException *exception) {
        if (error != NULL) {
            *error = DBKModelContextError(DBKModelContextErrorMappingFailed,
                                          DBKModelContextExceptionMessage(exception));
        }
        return nil;
    }
}

- (BOOL)callBeforeSaveForModel:(id<DBKPersistableModel>)model error:(NSError **)error {
    if (![model respondsToSelector:@selector(beforeSave:)]) {
        return YES;
    }
    BOOL ok = [model beforeSave:error];
    if (!ok && error != NULL && *error == nil) {
        *error = DBKModelContextError(DBKModelContextErrorCallbackFailed,
                                      @"beforeSave rejected the model.");
    }
    return ok;
}

- (void)callAfterSaveForModel:(id<DBKPersistableModel>)model {
    if ([model respondsToSelector:@selector(afterSave)]) {
        [model afterSave];
    }
}

- (void)callSaveFailedForModel:(id<DBKPersistableModel>)model error:(NSError *)error {
    if ([model respondsToSelector:@selector(afterSaveFailedWithError:)]) {
        [model afterSaveFailedWithError:error];
    }
}

- (BOOL)callBeforeDeleteForModel:(id<DBKPersistableModel>)model error:(NSError **)error {
    if (![model respondsToSelector:@selector(beforeDelete:)]) {
        return YES;
    }
    BOOL ok = [model beforeDelete:error];
    if (!ok && error != NULL && *error == nil) {
        *error = DBKModelContextError(DBKModelContextErrorCallbackFailed,
                                      @"beforeDelete rejected the model.");
    }
    return ok;
}

- (void)callAfterDeleteForModel:(id<DBKPersistableModel>)model {
    if ([model respondsToSelector:@selector(afterDelete)]) {
        [model afterDelete];
    }
}

- (void)callDeleteFailedForModel:(id<DBKPersistableModel>)model error:(NSError *)error {
    if ([model respondsToSelector:@selector(afterDeleteFailedWithError:)]) {
        [model afterDeleteFailedWithError:error];
    }
}

@end
