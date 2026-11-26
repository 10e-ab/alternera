package alterneraproxy.pluginhost;

/**
 * Why a source failed an exchange of a consumer it settles by the exchange's
 * outcome ({@link GenericSource}): the trigger's run rejected the message
 * ({@code reject}), asked for it again after its delay ({@code retry}), or
 * the source gave it back unsettled ({@code given_back}: its session closed,
 * its hold lapsed, the host reloaded or stopped). The route's own error
 * handling decides what the consumer does with it: an {@code onException}
 * for this class, or one that reads the exchange property {@value
 * #PROPERTY}, which holds the verdict.
 */
public final class SourceVerdictException extends RuntimeException {
    /** The exchange property holding the verdict, set beside the exception. */
    public static final String PROPERTY = "AlterneraSourceVerdict";

    private final String verdict;

    SourceVerdictException(String verdict, String message) {
        super(message, null, false, false);
        this.verdict = verdict;
    }

    /** {@code reject}, {@code retry} or {@code given_back}. */
    public String verdict() {
        return verdict;
    }
}
